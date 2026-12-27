import SyrusModel.PendingActionOnce

/-!
# Repair cards exist only while their precondition can hold

The Ruby proposal path asks the shared availability predicate before it writes
a card. Confirmation asks the same predicate again. An intervening state change
therefore either leaves the repair available and permits one effect, or turns
the request into a cancelled moot card without running the effect.
-/

namespace SyrusModel
namespace PendingActionRefusal

inductive ProposalResult where
  | refused | card
  deriving DecidableEq, Repr

def propose (available : Bool) : ProposalResult :=
  if available then .card else .refused

theorem card_only_if_available (available : Bool) :
    propose available = .card → available = true := by
  cases available <;> simp [propose]

inductive ConfirmResult where
  | effected | cancelledMoot
  deriving DecidableEq, Repr

def confirm (availableAtConfirm : Bool) : ConfirmResult :=
  if availableAtConfirm then .effected else .cancelledMoot

structure ProtocolState where
  availableAtProposal : Bool
  availableAtConfirm : Bool
  deriving DecidableEq, Repr

def run (state : ProtocolState) : ProposalResult × Option ConfirmResult :=
  match propose state.availableAtProposal with
  | .refused => (.refused, none)
  | .card => (.card, some (confirm state.availableAtConfirm))

theorem confirm_or_moot (availableAtConfirm : Bool) :
    confirm availableAtConfirm = .effected ∨
      confirm availableAtConfirm = .cancelledMoot := by
  cases availableAtConfirm <;> simp [confirm]

theorem protocol_refuses_or_confirms_safely (state : ProtocolState) :
    run state = (.refused, none) ∨
      run state = (.card, some .effected) ∨
      run state = (.card, some .cancelledMoot) := by
  cases state with
  | mk availableAtProposal availableAtConfirm =>
      cases availableAtProposal <;> cases availableAtConfirm <;>
        simp [run, propose, confirm]

end PendingActionRefusal
end SyrusModel
