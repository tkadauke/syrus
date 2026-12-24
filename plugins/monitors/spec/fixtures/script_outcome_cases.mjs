// Runs the real scriptOutcome over every termination on stdin (JSON).
import { readFileSync } from "node:fs";
import { scriptOutcome } from "../../runner/lib/script/outcome.mjs";

const HOST_FAILURES = {
  unreachable: { outcome: "unreachable", fields: { host: "h", error_class: "E" } },
  auth_failed: { outcome: "auth_failed", fields: { credential: "c" } },
  setup_failed: { outcome: "setup_failed", fields: { subject: "host:h" } },
  timeout: { outcome: "timeout", fields: { deadline: 1, last_state: {} } },
};

const cases = JSON.parse(readFileSync(0, "utf8"));
const results = cases.map((example) => scriptOutcome({
  deadlineExceeded: example.deadline_exceeded,
  deadlineMs: 1000,
  expectation: example.expectation_failed ? { assertion: "x", expected: 1, actual: 2, observed_at: "script" } : null,
  thrown: example.thrown ? { error_class: "Error", stack: "" } : null,
  hostFailure: HOST_FAILURES[example.host_failure] ?? null,
  exit: example.exited ? { code: 134, signal: null } : null,
}).outcome);
process.stdout.write(JSON.stringify(results));
