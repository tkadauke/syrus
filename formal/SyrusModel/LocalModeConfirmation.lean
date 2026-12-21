/-!
# Local Mode confirmation scope

A confirmation records the connected daemon/workspace and the human message
that started the turn. Execution compares those immutable facts with the
current daemon/workspace and permits only a turn authored by the chat owner.

The model abstracts each multi-field identity comparison to equality. It
covers all combinations of daemon identity, workspace identity, message
identity, and owner authorship. Connection lifetime after dispatch, daemon
execution, tool semantics, permission leases, and database races are outside
the domain; `LocalMode.lean` models dispatch linearization separately.
-/

namespace SyrusModel
namespace LocalModeConfirmation

structure Scope where
  daemon : Nat
  workspace : Nat
  turnMessage : Nat
  turnAuthor : Nat
deriving DecidableEq, Repr

/-- The real dispatch is allowed exactly when the confirmation's named
daemon/workspace remains current and its originating turn belongs to the
chat owner. -/
def mayExecute (confirmed current : Scope) (chatOwner : Nat) : Bool :=
  confirmed.daemon == current.daemon &&
    confirmed.workspace == current.workspace &&
    confirmed.turnMessage == current.turnMessage &&
    confirmed.turnAuthor == current.turnAuthor &&
    current.turnAuthor == chatOwner

theorem execution_is_scoped (confirmed current : Scope) (chatOwner : Nat)
    (allowed : mayExecute confirmed current chatOwner = true) :
    confirmed.daemon = current.daemon ∧
      confirmed.workspace = current.workspace ∧
      confirmed.turnMessage = current.turnMessage ∧
      confirmed.turnAuthor = chatOwner := by
  simp only [mayExecute, Bool.and_eq_true, beq_iff_eq] at allowed
  omega

/-- Before execution checked the captured scope, it could re-resolve a
different connected daemon/workspace and execute there. -/
theorem before_current_session_dispatch_counterexample :
    let confirmed : Scope := ⟨0, 0, 7, 1⟩
    let current : Scope := ⟨1, 1, 7, 1⟩
    confirmed.daemon ≠ current.daemon ∧
      confirmed.workspace ≠ current.workspace ∧
      current.turnAuthor = 1 := by
  decide

end LocalModeConfirmation
end SyrusModel
