/-!
# Provider probe result mapping

This model mirrors `ProviderProbes::Classifier#call`, which turns what one
provider probe produced into its typed result. The Ruby reads only structured
values; the model abstracts each to a Boolean fact:

* `matched`: a call the probe's MCP server recorded carries exactly the
  required arguments;
* `anyCall`: the server recorded at least one call;
* `timedOut`: the provider run reported a timeout;
* `couldNotStart`: the provider's outcome code is a start-failure outcome, or
  the command exited 126 or 127;
* `succeeded`: the invocation's own success verdict.

The order of the tests is the whole decision, and the theorems pin it: the
required call makes a probe pass whatever the process did afterwards, a
timeout outranks a start failure, a start failure outranks any other provider
error, and a clean run that never called the tool is `toolNotCalled` while one
that called it with other arguments is `wrongArguments`.
-/

namespace SyrusModel
namespace ProviderProbeResult

inductive Result where
  | passed | startFailed | toolNotCalled | wrongArguments | timeout | providerError
  deriving DecidableEq, Repr

structure Facts where
  matched : Bool
  anyCall : Bool
  timedOut : Bool
  couldNotStart : Bool
  succeeded : Bool

def classify (f : Facts) : Result :=
  if f.matched then .passed
  else if f.timedOut then .timeout
  else if f.couldNotStart then .startFailed
  else if !f.succeeded then .providerError
  else if !f.anyCall then .toolNotCalled
  else .wrongArguments

/-- The required call is the only way to pass, and it always passes. -/
theorem passed_iff (f : Facts) : classify f = .passed ↔ f.matched = true := by
  rcases f with ⟨m, a, t, c, s⟩
  cases m <;> cases a <;> cases t <;> cases c <;> cases s <;> simp [classify]

/-- A timeout outranks a start failure and every other provider error. -/
theorem timeout_outranks (f : Facts) (hm : f.matched = false) (ht : f.timedOut = true) :
    classify f = .timeout := by
  rcases f with ⟨m, a, t, c, s⟩
  simp_all [classify]

/-- A start failure outranks a plain provider error and any tool verdict. -/
theorem start_failure_outranks (f : Facts) (hm : f.matched = false) (ht : f.timedOut = false)
    (hc : f.couldNotStart = true) : classify f = .startFailed := by
  rcases f with ⟨m, a, t, c, s⟩
  simp_all [classify]

/-- A run that did not succeed, did not time out and could start is a provider error. -/
theorem failed_run_is_provider_error (f : Facts) (hm : f.matched = false) (ht : f.timedOut = false)
    (hc : f.couldNotStart = false) (hs : f.succeeded = false) : classify f = .providerError := by
  rcases f with ⟨m, a, t, c, s⟩
  simp_all [classify]

/-- Only a successful, untimed, startable run is judged on its tool calls. -/
theorem tool_verdicts_need_clean_run (f : Facts) :
    (classify f = .toolNotCalled ∨ classify f = .wrongArguments) →
      f.matched = false ∧ f.timedOut = false ∧ f.couldNotStart = false ∧ f.succeeded = true := by
  rcases f with ⟨m, a, t, c, s⟩
  cases m <;> cases a <;> cases t <;> cases c <;> cases s <;> simp [classify]

/-- With a recorded call that does not match, a clean run reports wrong arguments;
with none it reports the tool as not called. -/
theorem clean_run_verdict (f : Facts) (hm : f.matched = false) (ht : f.timedOut = false)
    (hc : f.couldNotStart = false) (hs : f.succeeded = true) :
    classify f = (if f.anyCall then .wrongArguments else .toolNotCalled) := by
  rcases f with ⟨m, a, t, c, s⟩
  cases a <;> simp_all [classify]

end ProviderProbeResult
end SyrusModel
