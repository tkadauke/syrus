// How a script ends is decided here, from facts the supervising process
// observed, never from what the script printed or the text of its error
// (DOC-49 4.3). The facts are:
//
//   deadlineExceeded  the supervisor ran out the script's deadline and killed it
//   expectation       the fields of the first failed `ctx.expect`, or null
//   thrown            { error_class, stack } when the function threw, else null
//   hostFailure       a typed failure the supervisor raised for a `ctx.http`
//                     call (a refused host, an unreachable one), or null
//   exit              { code, signal } when the sandbox ended without reporting
//                     how the function ended (crash, memory cap), else null
//
// Mirrored by formal/MonitorsModel/ScriptOutcome.lean.
export const SANDBOX_TERMINATED = "SandboxTerminated";

export function scriptOutcome(termination) {
  if (termination.deadlineExceeded) {
    return { outcome: "timeout", fields: { deadline: termination.deadlineMs, last_state: termination.lastState ?? { state: "script_running" } } };
  }
  if (termination.expectation) return { outcome: "assertion_failed", fields: termination.expectation };
  if (termination.thrown && termination.hostFailure) return { outcome: termination.hostFailure.outcome, fields: termination.hostFailure.fields };
  if (termination.thrown) {
    return { outcome: "script_error", fields: { error_class: termination.thrown.error_class, stack: termination.thrown.stack } };
  }
  if (termination.exit) {
    const { code, signal } = termination.exit;
    return { outcome: "script_error", fields: { error_class: SANDBOX_TERMINATED, stack: `exit_code=${code ?? "none"} signal=${signal ?? "none"}` } };
  }
  return { outcome: "passed", fields: {} };
}
