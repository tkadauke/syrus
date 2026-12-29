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

theorem card_only_if_available (available : Bool) :
    propose available = .pending → available = true := by
  cases available <;> simp [propose]

theorem confirm_or_moot (available : Bool) :
    confirm available (propose true) =
      if available then .confirmed else .cancelled := by
  cases available <;> decide

end PendingActionRefusal
end SyrusModel
