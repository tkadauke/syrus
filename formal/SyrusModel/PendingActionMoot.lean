import SyrusModel.PendingActionOnce

/-!
# Withdrawn or lapsed pending actions end cancelled and retire

These are the three ways an unexecuted request becomes moot. A requester
withdraws a pending request through `cancel!`; a confirmation whose authority
has lapsed or whose invocation was superseded reaches `fail_confirmation!`
with `AuthorizationLapsed`. In both cases the durable state is `cancelled`.
Once the outcome notification exists, `visible_in_chat_payload?` removes the
card, and the pending-only guard in `start_confirmation!` prevents a later
confirmation.

The model deliberately starts withdrawal in `pending` and lapse/supersession
in `confirming`. It excludes queued legacy actions, completed effects,
ordinary execution failures, notification delivery failure, and grouped
cards; those follow different transitions or visibility rules.
-/

namespace SyrusModel
namespace PendingActionMoot

open PendingActionOnce (Phase)

inductive Event where
  | withdraw | lapse | supersede | preconditionLapse
  deriving DecidableEq, Repr

structure State where
  phase : Phase
  outcomeNotified : Bool
  deriving DecidableEq, Repr

def before : Event → State
  | .withdraw => ⟨.pending, false⟩
  | .lapse | .supersede | .preconditionLapse => ⟨.confirming, false⟩

def makeMoot (_ : Event) (s : State) : State :=
  { s with phase := .cancelled }

def notifyOutcome (s : State) : State :=
  if s.phase = .cancelled then { s with outcomeNotified := true } else s

def cardPending (s : State) : Bool :=
  s.phase = .pending || s.phase = .confirming || !s.outcomeNotified

def canConfirm (s : State) : Bool := s.phase = .pending

def settle (event : Event) : State := notifyOutcome (makeMoot event (before event))

/-- For every input in the model's domain, withdrawal, lapse, and supersession
settle as cancellation, leave the pending-card list, and cannot be confirmed.
This quantifies over all events rather than checking one selected trace. -/
theorem every_request_is_cancelled_hidden_and_unconfirmable (event : Event) :
    let settled := settle event
    settled.phase = .cancelled ∧ cardPending settled = false ∧ canConfirm settled = false := by
  cases event <;> decide

end PendingActionMoot
end SyrusModel
