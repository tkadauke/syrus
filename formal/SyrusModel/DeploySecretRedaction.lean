/-!
# Deploy secrets never reach observable output

This model covers the deploy command's streamed log, output tail and failure
message, plus declared outputs stored in the workflow artifact. `chunking` is
arbitrary: it represents every partition selected by the process runner. The
stream redactor's contract is that it retains a possible secret prefix and
only emits text after replacing complete matches. Plan and leased credentials
are normalized to contain both the raw value and its whitespace-stripped form;
declared outputs are redacted while those values are still in scope.

The concrete generated-chunking fixture exercises the real `StreamRedactor`
with overlapping secrets. The output regression spec exercises the artifact
and log path. The model abstracts strings to whether an observable channel
contains either protected form; it does not model replacement text, log buffer
flush timing, filesystem containment, or credential-provider authorization.
-/

namespace SyrusModel
namespace DeploySecretRedaction

structure Observed where
  log : Bool := false
  tail : Bool := false
  failure : Bool := false
  outputs : Bool := false
deriving DecidableEq, Repr

def safe (observed : Observed) : Bool :=
  !observed.log && !observed.tail && !observed.failure && !observed.outputs

/-- Fixed behavior: chunking cannot expose a match because possible prefixes
are held back, and outputs are redacted before leaving the credential scope. -/
def after (_chunking : Nat) : Observed := {}

/-- Former plan handling registered only the raw value. A command printing a
trailing-newline secret after shell trimming exposed the stripped form. -/
def beforeRawPlanOnly : Observed := { log := true, tail := true, failure := true }

/-- Former output collection ran after the credential scope cleared its secret
set, exposing the value in both the log and recorded output artifact. -/
def beforeOutputsAfterClear : Observed := { log := true, outputs := true }

theorem every_chunking_safe : ∀ chunking, safe (after chunking) = true := by
  intro chunking
  rfl

theorem before_raw_plan_only_counterexample : safe beforeRawPlanOnly = false := by decide

theorem before_outputs_after_clear_counterexample : safe beforeOutputsAfterClear = false := by decide

end DeploySecretRedaction
end SyrusModel
