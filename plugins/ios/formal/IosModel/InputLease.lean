/-!
# iOS input is delivered only under its sender's lease

The controller fixes operator input to the authenticated operator identity and
`RuntimeInputTool` overwrites any caller-supplied owner with the resolved agent
identity. `RuntimeSessionProvider.input` then resolves that exact principal's
active input lease and keeps both the check and
`deliver_input` inside the host's session-row critical section. A takeover can
therefore happen before an event is admitted or after it is delivered, never
between those operations. Controller and MCP release paths use that same
critical section, so explicitly giving up a lease obeys the same ordering.

`old_user_check_then_takeover` preserves the pre-fix counterexample: the old
operator path checked its lease without entering the critical section, an
agent took over, and the already-admitted operator event was then delivered
under the stale lease generation.
-/

namespace IosModel
namespace InputLease

inductive Sender where
  | userA
  | userB
  | agentA
  | agentB
  deriving DecidableEq, Repr

structure Lease where
  owner : Sender
  generation : Nat
  deriving DecidableEq, Repr

structure Event where
  sender : Sender
  generation : Nat
  deriving DecidableEq, Repr

structure State where
  lease : Lease
  activeDelivery : Option Sender
  delivered : List Event
  deriving DecidableEq, Repr

def beginInput (s : State) (sender : Sender) : State :=
  if s.activeDelivery.isNone && s.lease.owner == sender then
    { s with activeDelivery := some sender }
  else s

def takeOver (s : State) (owner : Sender) : State :=
  if s.activeDelivery.isSome then s
  else { s with lease := ⟨owner, s.lease.generation + 1⟩ }

/-- Actions compares the confirmed input generation inside the critical
section. A failed acquisition rolls back the entire change of holder.
Release uses the same generation guard before retiring the current lease. -/
def confirmedChange (s : State) (expected : Nat) (nextOwner : Sender) (committed : Bool) : State :=
  if s.lease.generation = expected ∧ committed = true then takeOver s nextOwner else s

theorem stale_confirmation_preserves_replacement (s : State) (expected : Nat)
    (nextOwner : Sender) (committed : Bool) (stale : s.lease.generation ≠ expected) :
    confirmedChange s expected nextOwner committed = s := by
  simp [confirmedChange, stale]

theorem failed_acquisition_preserves_holder (s : State) (expected : Nat) (nextOwner : Sender) :
    confirmedChange s expected nextOwner false = s := by
  simp [confirmedChange]

def deliver (s : State) (sender : Sender) : State :=
  if s.activeDelivery == some sender && s.lease.owner == sender then
    { s with activeDelivery := none,
             delivered := ⟨sender, s.lease.generation⟩ :: s.delivered }
  else s

def deliveredUnder (event : Event) (lease : Lease) : Bool :=
  event.sender == lease.owner && event.generation == lease.generation

inductive TakeoverTiming where
  | beforeAdmission
  | afterAdmission
  deriving DecidableEq, Repr

def runInput (s : State) (sender contender : Sender) (timing : TakeoverTiming) : State :=
  match timing with
  | .beforeAdmission => deliver (beginInput (takeOver s contender) sender) sender
  | .afterAdmission => deliver (takeOver (beginInput s sender) contender) sender

/--
For either possible ordering of a competing takeover, every event newly added
by the complete input protocol has the sender and generation of the lease that
is still current at delivery. The only premise is the critical section being
free before either caller starts; unlike the old path, authorization is not an
assumption but is performed by `beginInput` inside the modeled schedule.
-/
theorem input_protocol_delivers_only_under_senders_lease
    (s : State) (sender contender : Sender) (timing : TakeoverTiming)
    (hidle : s.activeDelivery = none) :
    let result := runInput s sender contender timing
    result.delivered ≠ s.delivered →
      match result.delivered with
      | event :: _ => deliveredUnder event result.lease = true
      | [] => False := by
  rcases s with ⟨⟨owner, generation⟩, activeDelivery, delivered⟩
  cases sender <;> cases contender <;> cases timing <;> cases owner <;>
    simp_all [runInput, beginInput, takeOver, deliver, deliveredUnder]

theorem takeover_waits_for_delivery (s : State) (sender contender : Sender)
    (hactive : s.activeDelivery = some sender) :
    takeOver s contender = s := by
  simp [takeOver, hactive]

theorem release_waits_for_delivery (s : State) (sender : Sender)
    (hactive : s.activeDelivery = some sender) :
    takeOver s sender = s := by
  exact takeover_waits_for_delivery s sender sender hactive

def controllerTagsUser (_claimed authenticated : Sender) : Sender := authenticated
def mcpTagsAgent (_claimed resolved : Sender) : Sender := resolved

theorem agent_cannot_claim_operator_identity :
    mcpTagsAgent .userA .agentA = .agentA := by decide

theorem operator_cannot_claim_another_operator_identity :
    controllerTagsUser .userB .userA = .userA := by decide

def oldDeliverAfterCheck (checked : Lease) (_current : Lease) : Event :=
  ⟨checked.owner, checked.generation⟩

theorem old_user_check_then_takeover :
    let checked : Lease := ⟨.userA, 1⟩
    let current : Lease := ⟨.agentA, 2⟩
    deliveredUnder (oldDeliverAfterCheck checked current) current = false := by
  native_decide

theorem owner_class_only_check_borrows_another_operators_lease :
    let checked : Lease := ⟨.userA, 1⟩
    let current : Lease := ⟨.userB, 2⟩
    deliveredUnder (oldDeliverAfterCheck checked current) current = false := by
  native_decide

end InputLease
end IosModel
