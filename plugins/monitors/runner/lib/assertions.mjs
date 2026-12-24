import { SetupError } from "./errors.mjs";
import { OPERATORS, test } from "./compare.mjs";
import { queryPath } from "./jsonpath.mjs";
import { unsupportedKeyword, validate } from "./json_schema.mjs";
import { runScriptAssertion } from "./script/run.mjs";

// The built-in assertions (DOC-49 4.2). Each one looks at the result a step
// observed and returns null when it holds, or the typed `assertion_failed`
// fields: which assertion, what it expected, what was actual and where it was
// observed. An assertion that cannot be evaluated at all (an unknown type, an
// operator outside the set, a schema outside the supported subset) is a setup
// failure, never a pass and never a failed check.
const failure = (assertion, expected, actual, observedAt) => ({
  assertion: assertion.id ?? assertion.type,
  expected,
  actual,
  observed_at: observedAt,
});

function requireResult(assertion, result, key) {
  if (result[key] === undefined) throw new SetupError(`assertion:${assertion.id ?? assertion.type}`);
}

function compare(assertion, observation, observedAt) {
  const operator = assertion.op;
  if (!OPERATORS.includes(operator)) throw new SetupError(`assertion:${assertion.id ?? assertion.type}`);
  if (test(operator, observation, assertion.value)) return null;
  return failure(assertion, { op: operator, value: assertion.value ?? null }, observation.found ? observation.value : null, observedAt);
}

const ASSERTIONS = {
  status(assertion, result) {
    requireResult(assertion, result, "status");
    return compare(assertion, { found: true, value: result.status }, "status");
  },

  header(assertion, result) {
    requireResult(assertion, result, "headers");
    const name = String(assertion.name).toLowerCase();
    const found = Object.hasOwn(result.headers, name);
    return compare(assertion, { found, value: result.headers[name] }, `header:${name}`);
  },

  json(assertion, result) {
    requireResult(assertion, result, "body");
    if (!result.jsonValid) return failure(assertion, { op: assertion.op, value: assertion.value ?? null }, "not_json", "body");
    return compare(assertion, queryPath(result.json, assertion.path), `body:${assertion.path}`);
  },

  json_schema(assertion, result) {
    requireResult(assertion, result, "body");
    if (unsupportedKeyword(assertion.schema)) throw new SetupError(`assertion:${assertion.id ?? assertion.type}`);
    if (!result.jsonValid) return failure(assertion, "matches_schema", "not_json", "body");
    const violation = validate(assertion.schema, result.json);
    return violation ? failure(assertion, "matches_schema", violation, "body") : null;
  },

  body_contains(assertion, result) {
    requireResult(assertion, result, "body");
    if (result.body.includes(assertion.value)) return null;
    return failure(assertion, { op: "contains", value: assertion.value }, false, "body");
  },

  // A TypeScript function over the step's result (DOC-49 4.3). It decides by
  // its typed outcome, so a script that overruns or throws fails the step with
  // that outcome rather than a failed comparison.
  script(assertion, result, context) {
    return runScriptAssertion(assertion, result, context);
  },

  latency(assertion, result) {
    if (result.latency_ms <= assertion.max_ms) return null;
    return failure(assertion, { max_ms: assertion.max_ms }, result.latency_ms, "latency");
  },
};

// Checks a step's assertions in order. Returns { failure, artifacts }: the
// typed outcome and fields of the first one that does not hold, or null, and
// the evidence the checks themselves produced (a script assertion's log). An
// assertion that cannot be evaluated is a setup failure.
export async function checkAssertions(assertions, result, context) {
  const artifacts = [];
  for (const assertion of assertions ?? []) {
    const evaluate = ASSERTIONS[assertion.type];
    if (!evaluate) throw new SetupError(`assertion:${assertion.id ?? assertion.type}`);
    const verdict = await evaluate(assertion, result, context);
    if (verdict === null) continue;
    if (verdict.typed) {
      artifacts.push(...verdict.artifacts);
      if (verdict.typed.outcome !== "passed") return { failure: verdict.typed, artifacts };
      continue;
    }
    return { failure: { outcome: "assertion_failed", fields: verdict }, artifacts };
  }
  return { failure: null, artifacts };
}
