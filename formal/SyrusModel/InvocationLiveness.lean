/-!
# Invocation tokens authorize only their live Run or chat turn

This mirrors `McpInvocationContext`'s Run liveness and chat-turn identity
checks. A Run token is rejected whenever the Run is terminal, even before its
timestamp expires; an expired token is rescued only for an active Run. A
message-scoped chat token is accepted only when its message is the recorded
current turn, or for a legacy row with no recorded identity when a turn is
still live and the latest active user message is its message.

The main theorems quantify over every combination of the facts read by Ruby,
so scheduling is represented by arbitrary later authoritative states rather
than a selected trace. `ended_turn_never_authorizes` proves in particular that
the compatibility fallback cannot revive an ended turn. `before_fallback`
retains the pre-fix decision, which used the latest user message without first
requiring a live turn, and `before_fallback_revives_ended_turn` is its reachable
counterexample.

The model abstracts database lookup, signatures, worker binding, and expiry
timestamps to booleans. The fixture covers all 70 combinations in the model's
finite reachable domain; the theorems are not finite-domain proofs.
-/

namespace SyrusModel
namespace InvocationLiveness

structure RunInput where
  expired : Bool
  terminal : Bool
  active : Bool
  deriving DecidableEq, Repr

/-- `validate_run_expiry!`, after the Run and Job claims have matched. -/
def runAuthorizes (i : RunInput) : Bool :=
  i.active || (!i.terminal && !i.expired)

structure ChatInput where
  expired : Bool
  turnScoped : Bool
  recorded : Bool
  recordedMatches : Bool
  live : Bool
  fallbackMatches : Bool
  deriving DecidableEq, Repr

/-- `active_chat_turn_message_id`: recorded identity wins; legacy fallback is
available only while `turn_in_flight? || agent_busy?`. -/
def activeTurnMatches (i : ChatInput) : Bool :=
  if i.recorded then i.recordedMatches else i.live && i.fallbackMatches

/-- `validate_expiry!` followed by `validate_chat_turn_active!`. -/
def chatAuthorizes (i : ChatInput) : Bool :=
  !i.expired && (!i.turnScoped || activeTurnMatches i)

/-- The unsafe predecessor inferred the latest user message even after the
turn had ended. -/
def beforeFallback (i : ChatInput) : Bool :=
  !i.expired && (!i.turnScoped || if i.recorded then i.recordedMatches else i.fallbackMatches)

theorem terminal_run_never_authorizes (i : RunInput)
    (ht : i.terminal = true) (ha : i.active = false) :
    runAuthorizes i = false := by
  simp [runAuthorizes, ht, ha]

theorem expired_run_authorizes_only_while_active (i : RunInput)
    (he : i.expired = true) (ht : i.terminal = false) :
    runAuthorizes i = true ↔ i.active = true := by
  simp [runAuthorizes, he, ht]

theorem ended_turn_never_authorizes (i : ChatInput)
    (hs : i.turnScoped = true) (hl : i.live = false) (hr : i.recorded = false) :
    chatAuthorizes i = false := by
  simp [chatAuthorizes, activeTurnMatches, hs, hl, hr]

theorem scoped_chat_authorizes_only_current (i : ChatInput)
    (hs : i.turnScoped = true) (h : chatAuthorizes i = true) :
    i.expired = false ∧ activeTurnMatches i = true := by
  simp [chatAuthorizes, hs] at h
  exact h

theorem before_fallback_revives_ended_turn :
    beforeFallback ⟨false, true, false, false, false, true⟩ = true ∧
      chatAuthorizes ⟨false, true, false, false, false, true⟩ = false := by decide

def runInputs : List RunInput := [false, true].flatMap fun e =>
  [⟨e, false, false⟩, ⟨e, false, true⟩, ⟨e, true, false⟩]

def chatInputs : List ChatInput := [false, true].flatMap fun e =>
  [false, true].flatMap fun s => [false, true].flatMap fun r =>
  [false, true].flatMap fun rm => [false, true].flatMap fun l =>
  [false, true].map fun fm => ⟨e, s, r, rm, l, fm⟩

#guard runInputs.length == 6
#guard chatInputs.length == 64

end InvocationLiveness
end SyrusModel
