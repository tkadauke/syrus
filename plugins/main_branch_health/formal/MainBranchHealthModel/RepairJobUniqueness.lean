import SyrusModel.RuntimeSessionUniqueness

/-!
# A repository has at most one live main-branch repair Job

Every repair entry point converges on
`MainHealthChangedService.ensure_repair_job!`.  That method takes the
repository state's process mutex and database row lock before looking up a
live repair Job and, when none exists, creating one.  The lookup and create
therefore instantiate the host model's locked find-or-create protocol.

The model fixes one repository and admits any number of concurrent callers,
zero or one live repair Job initially, and every finite interleaving of
lookup, create, and closure actions.  A closure may occur between any two
caller actions.  Database row-lock exclusion and atomic commit/rollback are
represented by the single lock owner.  Job internals, health/evidence guards,
and activity states within the Ruby live-state set are abstracted: they can
prevent a create or classify the sole Job, but cannot add a second create
outside the locked protocol.

`before_two_callers_create` retains the reachable counterexample for the
unfixed protocol, where lookup and creation were not serialized.
-/

namespace MainBranchHealthModel
namespace RepairJobUniqueness

open SyrusModel.RuntimeSessionUniqueness

/-- Starting with at most one live repair Job, every finite schedule of any
number of callers and closures leaves at most one live repair Job. -/
theorem at_most_one_live_repair_job (existingLive : Nat) (schedule : List Action)
    (h : existingLive ≤ 1) :
    (run lockedStep (initial existingLive) schedule).live ≤ 1 :=
  after_one_live existingLive schedule h

/-- Before repository locking, two callers could both observe no live repair
Job and then each create one. -/
theorem before_two_callers_create :
    (run unlockedStep twoStarters
      [.lookup 0, .lookup 1, .create 0, .create 1]).live = 2 :=
  before_two_starters_create

end RepairJobUniqueness
end MainBranchHealthModel
