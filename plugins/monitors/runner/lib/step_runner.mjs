import { firstFailure } from "./assertions.mjs";
import { SetupError } from "./errors.mjs";
import { queryPath } from "./jsonpath.mjs";
import { http } from "./steps/http.mjs";
import { pollStep } from "./steps/poll.mjs";
import { wait } from "./steps/wait.mjs";

const SIMPLE_TYPES = { http, wait };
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
    const failed = firstFailure(step.assertions, observation.result);
    if (failed) return { outcome: "assertion_failed", fields: failed, artifacts: observation.artifacts };
    runExtracts(step, observation, type, context);
    return { outcome: "passed", fields: {}, artifacts: observation.artifacts };
  } catch (error) {
    if (error instanceof SetupError) return { outcome: "setup_failed", fields: { subject: error.subject }, artifacts: [] };
    throw error;
  }
}

export const builtinExecutors = Object.fromEntries(
  Object.keys(STEP_TYPES).map((name) => [name, { execute: executeBuiltin }]),
);
