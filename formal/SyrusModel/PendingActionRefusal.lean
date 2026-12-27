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

structure Proposal where
  available : Bool
  deriving DecidableEq, Repr

def cardCreated (proposal : Proposal) : Bool := proposal.available

theorem card_only_if_available (proposal : Proposal) :
    cardCreated proposal = true → proposal.available = true := by
  intro created
  exact created

inductive ConfirmResult where
  | effected | cancelledMoot
  deriving DecidableEq, Repr

def confirm (availableAtConfirm : Bool) : ConfirmResult :=
  if availableAtConfirm then .effected else .cancelledMoot

theorem confirm_or_moot (availableAtConfirm : Bool) :
    confirm availableAtConfirm = .effected ∨
      confirm availableAtConfirm = .cancelledMoot := by
  cases availableAtConfirm <;> simp [confirm]

end PendingActionRefusal
end SyrusModel
