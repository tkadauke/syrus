import { SetupError } from "../errors.mjs";
import { request } from "../steps/http.mjs";
import { runInSandbox } from "./sandbox.mjs";

const DEFAULT_DEADLINE_MS = 30_000;
const MODULE_PREFIX = "monitor:";

// What a script may ask of the world: requests to the target's allow-listed
// hosts with the credentials the monitor names, and sleeping. Anything the
// allow-list or the credentials refuse is a typed failure, never a response.
function makeHost(context) {
  return {
    sleep: (ms) => context.sleep(ms),
    async http(options, { budgetMs }) {
      const config = requestConfig(options);
      let observation;
      try {
        observation = await request(config, { ...context, budgetMs });
      } catch (error) {
        if (error instanceof SetupError) return { failure: { outcome: "setup_failed", fields: { subject: error.subject } }, artifacts: [] };
        throw error;
      }
      if (observation.failure) return { failure: observation.failure, artifacts: observation.artifacts };
      const { status, headers, body } = observation.result;
      return { response: { status, headers, body }, artifacts: observation.artifacts };
    },
  };
}

// The request a script described, reduced to the fields a request has. A value
// of the wrong kind is a setup failure naming the field.
function requestConfig(options) {
  const config = {};
  if (options.method !== undefined) config.method = String(options.method);
  if (typeof options.url === "string") config.url = options.url;
  else if (typeof options.path === "string") config.path = options.path;
  else throw new SetupError("step_config:url");
  if (options.headers !== undefined) {
    const headers = options.headers;
    if (headers === null || typeof headers !== "object" || !Object.values(headers).every((value) => typeof value === "string")) throw new SetupError("step_config:headers");
    config.headers = headers;
  }
  if (options.body !== undefined) config.body = options.body;
  if (options.credential !== undefined) config.credential = String(options.credential);
  if (Number.isFinite(options.timeout_ms)) config.timeout_ms = options.timeout_ms;
  return config;
}

// The declared shared modules, importable as `monitor:<name>`.
function moduleFiles(context) {
  return Object.fromEntries(Object.entries(context.modules ?? {}).map(([name, module]) => [`${MODULE_PREFIX}${name}`, module.source]));
}

// Where the function to call lives: the step's inline source (`default`), or
// the named export of a declared shared module.
function entryOf(config, files) {
  if (typeof config.source === "string") return { files: { ...files, main: config.source }, entry: { module: "main", export: "default" } };
  const name = `${MODULE_PREFIX}${config.module}`;
  if (!Object.hasOwn(files, name)) throw new SetupError(`module:${config.module}`);
  return { files, entry: { module: name, export: config.export } };
}

function logArtifact(logs) {
  return logs.length ? [{ kind: "script_log", content_type: "text/plain", content: logs.join("\n") }] : [];
}

async function run(config, context, { args = [], http, deadlineMs, extraContext = {} }) {
  const { files, entry } = entryOf(config, moduleFiles(context));
  const outcome = await runInSandbox({
    files, entry, args, http, deadlineMs,
    context: {
      vars: context.vars,
      run: context.run,
      target: { name: context.target.name, base_url: context.target.base_url },
      ...extraContext,
    },
    host: makeHost(context),
  });
  // Values the script wrote stay for later steps and teardown, whatever
  // happened to the script afterwards.
  Object.assign(context.vars, outcome.vars);
  return { ...outcome, artifacts: [...logArtifact(outcome.logs), ...outcome.evidence] };
}

const deadlineOf = (configured, context) => Math.min(configured ?? DEFAULT_DEADLINE_MS, context.budgetMs ?? Infinity);

// The `script` step (DOC-49 4.3): passes when the function returns. Its result
// carries the time it took, so a latency assertion applies like to any step.
export const scriptStep = {
  async observe(step, context) {
    const startedAt = performance.now();
    const done = await run(step.config, context, { http: true, deadlineMs: deadlineOf(step.config.timeout_ms, context) });
    if (done.outcome !== "passed") return { failure: { outcome: done.outcome, fields: done.fields }, artifacts: done.artifacts };
    return { result: { type: "script", latency_ms: Math.round(performance.now() - startedAt) }, artifacts: done.artifacts };
  },
  extract: () => null,
};

// The `script` assertion: the same kind of function, given the step's result.
// It returns nothing or fails an expectation; the typed outcome it ends with is
// the step's. A failed expectation names the assertion and what was observed.
export async function runScriptAssertion(assertion, result, context) {
  const subject = result && typeof result === "object" ? JSON.parse(JSON.stringify(result, (key, value) => (key === "jsonValid" ? undefined : value))) : null;
  const done = await run(assertion, context, { args: [subject], http: false, deadlineMs: deadlineOf(assertion.timeout_ms, context) });
  const fields = done.outcome === "assertion_failed"
    ? { ...done.fields, assertion: assertion.id ?? "script", observed_at: `script:${done.fields.assertion}` }
    : done.fields;
  return { typed: { outcome: done.outcome, fields }, artifacts: done.artifacts };
}
