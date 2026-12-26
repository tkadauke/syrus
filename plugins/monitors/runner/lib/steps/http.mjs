import { redactBody, redactUrl } from "../redact.mjs";
import { SetupError } from "../errors.mjs";
import { substitute } from "../vars.mjs";

const BODY_LIMIT_BYTES = 4 * 1024 * 1024;
const ARTIFACT_BODY_LIMIT = 1024 * 1024;

// `host` or `host:port`, the form a target's allow-list holds: the port is
// left off when it is the scheme's default.
export function hostKey(url) {
  const port = url.port === "" ? null : url.port;
  return port ? `${url.hostname.toLowerCase()}:${port}` : url.hostname.toLowerCase();
}

// Resolves the request URL and refuses it before anything is sent unless its
// host is on the target's allow-list.
export function resolveUrl(config, target) {
  let url;
  try {
    url = config.url ? new URL(config.url) : new URL(`${target.base_url}${config.path}`);
  } catch {
    throw new SetupError(config.url ? "step_config:url" : "step_config:path");
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") throw new SetupError(`host:${url.host}`);
  const allowed = (target.allowed_hosts ?? []).map((host) => host.toLowerCase());
  if (!allowed.includes(hostKey(url))) throw new SetupError(`host:${hostKey(url)}`);
  return url;
}

function buildRequest(config, context, templates) {
  const resolved = templates ? substitute(config, context.vars) : config;
  const url = resolveUrl(resolved, context.target);
  const method = String(resolved.method ?? "GET").toUpperCase();
  const headers = { ...(resolved.headers ?? {}) };
  let body;
  if (resolved.body !== undefined && method !== "GET" && method !== "HEAD") {
    if (typeof resolved.body === "string") {
      body = resolved.body;
    } else {
      body = JSON.stringify(resolved.body);
      if (!Object.keys(headers).some((name) => name.toLowerCase() === "content-type")) headers["content-type"] = "application/json";
    }
  }
  return { url, method, headers, body, credential: resolved.credential, timeoutMs: Math.min(resolved.timeout_ms ?? 30_000, context.budgetMs ?? Infinity) };
}

// Reads the body incrementally and cancels the stream once the cap is
// reached, so an oversized or endless response is never buffered whole.
async function readBody(response) {
  if (!response.body) return "";
  const reader = response.body.getReader();
  const chunks = [];
  let total = 0;
  while (total < BODY_LIMIT_BYTES) {
    const { done, value } = await reader.read();
    if (done) break;
    const remaining = BODY_LIMIT_BYTES - total;
    const chunk = value.length > remaining ? value.subarray(0, remaining) : value;
    chunks.push(chunk);
    total += chunk.length;
  }
  if (total >= BODY_LIMIT_BYTES) await reader.cancel().catch(() => {});
  return Buffer.concat(chunks).toString("utf8");
}

function parseJson(body) {
  try {
    return { jsonValid: true, json: JSON.parse(body) };
  } catch {
    return { jsonValid: false, json: undefined };
  }
}

// Transport failures are classified from the structured error alone: the
// class of the abort, or the system error code the transport attached. Never
// from the message.
function transportFailure(error, request) {
  if (error?.name === "TimeoutError" || error?.name === "AbortError") {
    return { outcome: "timeout", fields: { deadline: request.timeoutMs, last_state: { state: "no_response" } } };
  }
  const cause = error?.cause ?? error;
  const errorClass = cause?.code ?? cause?.name ?? cause?.constructor?.name ?? "Error";
  return { outcome: "unreachable", fields: { host: hostKey(request.url), error_class: String(errorClass) } };
}

// The evidence objects are redacted while still structured, so a header named
// like a secret (`Cookie`, `Set-Cookie`, `X-Api-Key`) is masked by its key
// before the object is serialised.
const identity = (value) => value;


const requestArtifact = (request, redact = identity) => ({
  kind: "request_body",
  content_type: "application/json",
  content: JSON.stringify(redact({ method: request.method, url: redactUrl(request.url, redact), headers: request.headers, body: redactBody(request.body ?? null, redact) }), null, 2),
});

const responseArtifact = (result, redact = identity) => ({
  kind: "response_body",
  content_type: "application/json",
  content: JSON.stringify(redact({ status: result.status, headers: result.headers, body: redactBody(result.body.slice(0, ARTIFACT_BODY_LIMIT), redact) }), null, 2),
});

// A request with no credential is sent from here.
async function plainResponse(request, context) {
  const response = await context.fetch(request.url, {
    method: request.method,
    headers: request.headers,
    body: request.body,
    redirect: "manual",
    signal: AbortSignal.timeout(request.timeoutMs),
  });
  const body = await readBody(response);
  return {
    status: response.status,
    headers: Object.fromEntries([...response.headers].map(([name, value]) => [name.toLowerCase(), value])),
    body,
  };
}

// A request that carries a credential is made by the supervisor, inside the
// credential's lease: the credential never reaches this process.
async function credentialedResponse(request, context) {
  let response;
  try {
    response = await context.credentialedRequest?.({
      ref: request.credential,
      url: request.url.toString(),
      method: request.method,
      headers: request.headers,
      body: request.body,
      timeout_ms: request.timeoutMs,
    });
  } catch {
    response = null;
  }
  if (!response) throw new SetupError(`credential:${request.credential}`);
  return response;
}

function structuredTransportFailure(error, request) {
  if (error.kind === "timeout") return { outcome: "timeout", fields: { deadline: request.timeoutMs, last_state: { state: "no_response" } } };
  return { outcome: "unreachable", fields: { host: hostKey(request.url), error_class: String(error.error_class ?? "Error") } };
}

// Sends the request once. Returns { failure } for a step that could not
// observe a response, or { result, artifacts } for one that did. A 401 or 403
// on a request that carried a credential is an `auth_failed`, decided by the
// status code alone, unless the caller is a script that reads the status
// itself (`authFailure: false`). Templates in the config are filled from the
// run's variables for a step, never for a script, which builds its own values.
async function perform(config, context, { templates, authFailure }) {
  const request = buildRequest(config, context, templates);
  const artifacts = [requestArtifact(request, context.redact)];
  const startedAt = performance.now();
  let response;
  try {
    response = request.credential ? await credentialedResponse(request, context) : await plainResponse(request, context);
  } catch (error) {
    if (error instanceof SetupError) throw error;
    return { failure: transportFailure(error, request), artifacts };
  }
  if (response.transport_error) return { failure: structuredTransportFailure(response.transport_error, request), artifacts };
  const body = response.body;
  const result = {
    type: "http",
    status: response.status,
    headers: response.headers,
    body,
    latency_ms: Math.round(performance.now() - startedAt),
    ...parseJson(body),
  };
  artifacts.push(responseArtifact(result, context.redact));
  if (authFailure && config.credential && (response.status === 401 || response.status === 403)) {
    return { failure: { outcome: "auth_failed", fields: { credential: config.credential } }, artifacts };
  }
  return { result, artifacts };
}

// One request made by a script through `ctx.http`: the same allow-list, the
// same named credentials, no templates, and the status left to the script.
export const request = (config, context) => perform(config, context, { templates: false, authFailure: false });

export const http = {
  observe: (step, context) => perform(step.config, context, { templates: true, authFailure: true }),

  // Values a later step can read: the parsed body, a header, the status or the body.
  extract(extract, result) {
    switch (extract.source) {
      case "status": return { found: true, value: result.status };
      case "body": return { found: true, value: result.body };
      case "header": {
        const name = String(extract.path).toLowerCase();
        return { found: Object.hasOwn(result.headers, name), value: result.headers[name] };
      }
      default: return null;
    }
  },
};
