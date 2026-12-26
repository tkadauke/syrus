import { checkAssertions } from "./assertions.mjs";
import { SetupError } from "./errors.mjs";
import { queryPath } from "./jsonpath.mjs";
import { browser } from "./steps/browser.mjs";
import { http } from "./steps/http.mjs";
import { pollStep } from "./steps/poll.mjs";
import { scriptStep } from "./script/run.mjs";
import { wait } from "./steps/wait.mjs";
import { email } from "./steps/email.mjs";
import { tcp } from "./steps/tcp.mjs";
import { tls } from "./steps/tls.mjs";

const SIMPLE_TYPES = { http, browser, email, tcp, tls, wait, script: scriptStep };
export const STEP_TYPES = { ...SIMPLE_TYPES, poll: pollStep(SIMPLE_TYPES) };

// Reads the value an extract names from a step's result.
function extractValue(extract, result, type) {
  if (extract.source === "json") {
    if (!result.jsonValid) return { found: false };
    return queryPath(result.json, extract.path);
  }
  return (type.extract?.(extract, result)) ?? { found: false };
}

// Extracts become run variables for later steps. A value that is not there is
// a setup failure naming the variable.
function runExtracts(step, observation, type, context) {
  const sourceType = observation.inner ?? type;
  for (const extract of step.extracts ?? []) {
    const found = extractValue(extract, observation.result, sourceType);
    if (!found.found || found.value === undefined || found.value === null) throw new SetupError(`variable:${extract.name}`);
    context.vars[extract.name] = found.value;
  }
}

// Runs one built-in step: observe, check its assertions in order, then keep its
// extracts. The outcome is decided here, from structured values.
export async function executeBuiltin(step, context) {
  const type = STEP_TYPES[step.type];
  try {
    const observation = await type.observe(step, context);
    if (observation.failure) return { ...observation.failure, artifacts: observation.artifacts };
    // A poll has already held its own assertions on the attempt it accepted.
    const checked = observation.assertionsChecked ? { failure: null, artifacts: [] } : await checkAssertions(step.assertions, observation.result, context);
    const artifacts = [...observation.artifacts, ...checked.artifacts];
    if (checked.failure) return { ...checked.failure, artifacts };
    runExtracts(step, observation, type, context);
    return { outcome: "passed", fields: {}, artifacts };
  } catch (error) {
    if (error instanceof SetupError) return { outcome: "setup_failed", fields: { subject: error.subject }, artifacts: [] };
    throw error;
  }
}

export const builtinExecutors = Object.fromEntries(
  Object.keys(STEP_TYPES).map((name) => [name, { execute: executeBuiltin }]),
);
