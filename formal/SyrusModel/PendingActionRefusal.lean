/-!
# Pending repair actions are offered only while available

The proposal path creates no card when its precondition is false. A card that
was available at proposal time is checked again at confirmation: it either
executes while still available or settles cancelled as moot.
-/

namespace SyrusModel
namespace PendingActionRefusal

inductive CardState where
  | absent | pending | confirmed | cancelled
  deriving DecidableEq, Repr

def propose (available : Bool) : CardState :=
  if available then .pending else .absent

def confirm (available : Bool) : CardState → CardState
  | .pending => if available then .confirmed else .cancelled
  | state => state

-- A stored automatic retry creates a workflow. Only a failed-step retry
-- resumes a step, so its eligibility does not govern the automatic mode.
inductive RetryMode where
  | automatic | failedStep | fromSource

def retryAvailable (workflowEligible stepEligible sourceEligible : Bool) : RetryMode → Bool
  | .automatic => workflowEligible
  | .failedStep => stepEligible
  | .fromSource => sourceEligible

theorem automatic_retry_after_success (sourceEligible : Bool) :
    propose (retryAvailable true false sourceEligible .automatic) = .pending ∧
    propose (retryAvailable true false sourceEligible .failedStep) = .absent := by
  exact ⟨rfl, rfl⟩

theorem card_only_if_available (available : Bool) :
    propose available = .pending → available = true := by
  cases available <;> simp [propose]

theorem confirm_or_moot (available : Bool) :
    confirm available (propose true) =
      if available then .confirmed else .cancelled := by
  cases available <;> decide

end PendingActionRefusal
end SyrusModel
