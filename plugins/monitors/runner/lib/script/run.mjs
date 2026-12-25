import { SetupError } from "../errors.mjs";
import { BrowserUnavailable, activeSession, sessionFor } from "../browser/session.mjs";
import { performAction } from "../steps/browser.mjs";
import { request } from "../steps/http.mjs";
import { runInSandbox } from "./sandbox.mjs";

const DEFAULT_DEADLINE_MS = 30_000;

// Whether scripts of this run get `ctx.page`: the monitor has a browser step.
// The runner sets it from the run's definition when the run starts.
let pageAvailable = false;
export const setPageAvailable = (available) => { pageAvailable = Boolean(available); };

// The page operations a script may ask for, as the browser step's actions.
const PAGE_ACTIONS = {
  goto: ({ url, path }) => ({ action: "visit", ...(typeof url === "string" ? { url } : { path: String(path ?? "/") }) }),
  fill: ({ selector, value }) => ({ action: "fill", selector: String(selector), value: String(value) }),
  select: ({ selector, value }) => ({ action: "select", selector: String(selector), value: String(value) }),
  click: ({ selector }) => ({ action: "click", selector: String(selector) }),
  waitFor: ({ selector }) => ({ action: "wait_for", selector: String(selector) }),
};

// Answers a read of the page: nothing here changes it.
async function readPage(page, args) {
  const locator = args.selector === undefined ? null : page.locator(String(args.selector)).first();
  switch (args.op) {
    case "url": return page.url();
    case "text": return (await locator.count()) > 0 ? (await locator.innerText()).trim() : null;
    case "count": return page.locator(String(args.selector)).count();
    case "isVisible": return locator.isVisible();
    default: throw new SetupError(`page_operation:${args.op}`);
  }
}
const MODULE_PREFIX = "monitor:";

// What a script may ask of the world: requests to the target's allow-listed
// hosts with the credentials the monitor names, and sleeping. Anything the
// allow-list or the credentials refuse is a typed failure, never a response.
function makeHost(context) {
  return {
    sleep: (ms) => context.sleep(ms),
    // One operation on the run's page, held to the same allow-list as a
    // browser step. Its failures are typed the same way.
    async page(args, { budgetMs }) {
      let session;
      let page;
      try {
        session = sessionFor(context);
        page = await session.start();
      } catch (error) {
        if (error instanceof BrowserUnavailable) return { failure: { outcome: "setup_failed", fields: { subject: "capability:browser" } }, artifacts: [] };
        throw error;
      }
      try {
        if (args.op === "screenshot") return { value: null, artifacts: [await session.screenshot()] };
        const build = PAGE_ACTIONS[args.op];
        if (!build) return { value: await readPage(page, args), artifacts: [] };
        const failure = await performAction(session, page, build(args), { context, deadline: budgetMs, timeout: budgetMs });
        return failure ? { failure, artifacts: session.takeLogArtifacts() } : { value: null, artifacts: [] };
      } catch (error) {
        if (error instanceof SetupError) return { failure: { outcome: "setup_failed", fields: { subject: error.subject } }, artifacts: [] };
        throw error;
      }
    },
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
  const page = http && pageAvailable;
  const { files, entry } = entryOf(config, moduleFiles(context));
  const outcome = await runInSandbox({
    files, entry, args, http, page, deadlineMs,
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
  // What the page logged while the script ran belongs to the script.
  const pageLogs = page ? (activeSession()?.takeLogArtifacts() ?? []) : [];
  return { ...outcome, artifacts: [...logArtifact(outcome.logs), ...outcome.evidence, ...pageLogs] };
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
