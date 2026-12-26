/-!
# Automatic retry recoveries require retryable Problems

This models `Steps::Base.recovers`, `recovers_scope`, and `recovery_for` after
resolution against `Problem::Kind::BUILT_IN_ENTRIES`. A declaration carries
the canonical Problem's retryability; lookup changes which declaration wins,
but not that canonical value.

`branch` is the named non-retry exception. It builds a repair branch after
the world underneath publication moved; it does not repeat the failed action.
That is why `pr_open` may automatically recover `branch_diverged`, and
`publication_step` may automatically recover `landing_base_moved_regrade`,
even though both Problems are non-retryable. The suspected bug therefore
does not reproduce: both declarations use the intended non-retry action.
-/

namespace SyrusModel
namespace RecoveryRetryability

inductive Action where
  | retryStep | rerunIteration | restartGradeLoop | branch | other
  deriving DecidableEq, Repr

structure Declaration where
  action : Action
  automatic : Bool
  retryable : Bool
  deriving DecidableEq, Repr

def retryAction : Action → Bool
  | .retryStep | .rerunIteration | .restartGradeLoop => true
  | .branch | .other => false

/-- The declaration invariant checked against every registered Step/Problem pair. -/
def valid (d : Declaration) : Bool :=
  !d.automatic || d.retryable || d.action == .branch

theorem automatic_retry_requires_retryable
    (d : Declaration) (hv : valid d = true)
    (ha : d.automatic = true) (hr : retryAction d.action = true) :
    d.retryable = true := by
  cases d with
  | mk action automatic retryable =>
    cases action <;> cases automatic <;> cases retryable <;>
      simp_all [valid, retryAction]

theorem automatic_nonretryable_is_named_branch
    (d : Declaration) (hv : valid d = true)
    (ha : d.automatic = true) (hn : d.retryable = false) :
    d.action = .branch := by
  cases d with
  | mk action automatic retryable =>
    cases action <;> cases automatic <;> cases retryable <;>
      simp_all [valid]

/-- Without naming `branch` as the exception, today's intentional publication
repair declarations would be rejected. -/
theorem example_branch_nonretry_exception_is_valid :
    valid ⟨.branch, true, false⟩ = true := by decide

end RecoveryRetryability
end SyrusModel
