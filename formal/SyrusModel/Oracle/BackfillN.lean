import SyrusModel.RuntimeAbortBarrier
import SyrusModel.Oracle.Protocol

/-!
# Runtime abort barrier as an oracle model (formal/ORACLE.md)

`RuntimeAbortBarrier` is a property of interleavings: one provider mutation
(take the control barrier, check its lease, dispatch, release) racing one
operator abort (take the barrier or give up busy, revoke, release). The oracle
fixes the interleaving and whether the mutation holds the barrier longer than
the abort waits (`slow`). An input is one of the model's `orders` with the
barrier in place (`step true slow`), which is the code today; the no-barrier
counterexample (`before_dispatch_after_abort`) has no Ruby to compare.

The answer is the final state: whether the mutation dispatched, whether it
dispatched after the abort returned or without an active lease, how the abort
ended (`revoked`, `busy`, or still `pending` because it is still waiting for
the barrier), and whether the agent lease is still active.

`fixture_answers_are_the_proofs` ties the answer to the theorems: no fixture
case dispatches after the abort or without a lease, and a revoked abort leaves
the lease inactive.
-/

namespace SyrusModel
namespace Oracle
namespace RuntimeAbortBarrierOracle

open Lean
open RuntimeAbortBarrier

def evName : Ev → String
  | .mTake => "m_take"
  | .mCheck => "m_check"
  | .mDispatch => "m_dispatch"
  | .mRelease => "m_release"
  | .aTake => "a_take"
  | .aRevoke => "a_revoke"
  | .aRelease => "a_release"

def evTable : List (Ev × String) :=
  [.mTake, .mCheck, .mDispatch, .mRelease, .aTake, .aRevoke, .aRelease].map fun e => (e, evName e)

structure Input where
  /-- The mutation holds the barrier longer than the abort waits for it. -/
  slow : Bool
  /-- The interleaving, e.g. `m_take`, `a_take`, `a_revoke`. A second `a_take`
  is the abort retrying after a wait. -/
  events : List String
  deriving ToJson, FromJson

structure Output where
  /-- The provider mutation was dispatched. -/
  dispatched : Bool
  /-- It was dispatched after the abort had returned. -/
  dispatched_after_abort : Bool
  /-- It was dispatched while its lease was not active. -/
  dispatched_without_lease : Bool
  /-- `revoked` (abort returned), `busy` (abort gave up), `pending` (still waiting). -/
  abort : String
  /-- The agent lease is still active. -/
  lease_active : Bool
  deriving ToJson, FromJson, BEq

def answerEvents (slow : Bool) (es : List Ev) : Output :=
  let s : RuntimeAbortBarrier.S := RuntimeAbortBarrier.run true slow RuntimeAbortBarrier.init es
  { dispatched := s.dispatched
    dispatched_after_abort := s.dispatchedAfterAbort
    dispatched_without_lease := s.dispatchedWithoutLease
    abort := if s.abortDone then "revoked" else if s.abortBusy then "busy" else "pending"
    lease_active := s.leaseActive }

def answer (i : Input) : Except String Output := do
  let es ← i.events.mapM fun n => enumFromJson "event" evTable (toJson n)
  pure (answerEvents i.slow es)

def cases : List Input :=
  [true, false].flatMap fun slow => orders.map fun es => ⟨slow, es.map evName⟩

theorem fixture_answers_are_the_proofs :
    ([true, false].all fun slow => orders.all fun es =>
      let o := answerEvents slow es
      !o.dispatched_after_abort && !o.dispatched_without_lease &&
        (o.abort != "revoked" || !o.lease_active)) = true := by
  native_decide

#guard cases.length == 210
-- The mutation dispatches first; the abort waits for it, then revokes.
#guard answerEvents false [.mTake, .mCheck, .aTake, .mDispatch, .mRelease, .aTake, .aRevoke, .aRelease] ==
  { dispatched := true, dispatched_after_abort := false, dispatched_without_lease := false,
    abort := "revoked", lease_active := false }
-- A slow mutation holds the barrier: the abort reports busy and revokes nothing.
#guard (answerEvents true [.mTake, .aTake, .aRevoke, .aRelease, .mCheck, .mDispatch, .mRelease]).abort == "busy"
-- The abort revokes first: the mutation's check fails and nothing is dispatched.
#guard !(answerEvents true [.aTake, .aRevoke, .aRelease, .mTake, .mCheck, .mDispatch, .mRelease]).dispatched

def model : Model := Model.ofPartial "runtime_abort_barrier" .fixture answer cases

end RuntimeAbortBarrierOracle

/-- The models of this module. -/
def backfillNModels : List Model := [RuntimeAbortBarrierOracle.model]

#guard backfillNModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
