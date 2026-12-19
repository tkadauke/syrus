/-!
# Runtime provider results are fenced by session generation and lifecycle

This models `RuntimeSessions::ResultFence#settle` and the result-handling part
of `Mcp::Tools::RuntimeSessionToolSupport#with_provider_call`. A provider result
remembers the runtime operation id (and therefore the lease) current when its
call was admitted. At settlement the Ruby reloads the authoritative session:
terminal state wins, then a changed operation generation, and only an equal
generation on a nonterminal session is usable.

Proved over every session state and optional pair of operation ids: a result is
usable exactly when its generation is still current and the session is not
terminal (`usable_iff_current_and_live`); every other result is diagnostic and
logged (`every_rejection_is_diagnostic`, `no_stale_result_is_returned`). The
generation check is load-bearing: without it, a result from an older operation
can be returned (`before_generation_check_returns_obsolete`).

`settle` is the linearization point. The session can legitimately stop after
that reload and before the MCP response is delivered; no lock can make the
already-produced response and every future lifecycle transition atomic. This
is harmless under the Ruby contract: the theorem is about authoritative state
when the fence checks, while a stop ordered before that check is rejected.
-/

namespace SyrusModel
namespace RuntimeResultFence

inductive SessionState where
  | starting | running | failed | stopping | stopped
  deriving DecidableEq, Repr

inductive Reason where
  | sessionTerminal | operationGenerationChanged
  deriving DecidableEq, Repr

structure Verdict where
  usable : Bool
  reason : Option Reason
  diagnostic : Bool
  logged : Bool
  deriving DecidableEq, Repr

def terminal : SessionState → Bool
  | .failed | .stopping | .stopped => true
  | .starting | .running => false

/-- `ResultFence#settle`; equality of operation ids also binds the result to
the lease recorded by that operation rather than a later takeover's lease. -/
def settle (opened current : Option Nat) (state : SessionState) : Verdict :=
  if terminal state then
    ⟨false, some .sessionTerminal, true, true⟩
  else if current != opened then
    ⟨false, some .operationGenerationChanged, true, true⟩
  else
    ⟨true, none, false, false⟩

/-- The unsafe predecessor: checking terminal state but not generation. -/
def settleBefore (_opened _current : Option Nat) (state : SessionState) : Verdict :=
  if terminal state then ⟨false, some .sessionTerminal, true, true⟩
  else ⟨true, none, false, false⟩

theorem usable_iff_current_and_live (opened current : Option Nat) (state : SessionState) :
    (settle opened current state).usable = true ↔
      terminal state = false ∧ current = opened := by
  cases state <;> by_cases h : current = opened <;> simp [settle, terminal, h]

theorem every_rejection_is_diagnostic (opened current : Option Nat) (state : SessionState) :
    (settle opened current state).usable = false →
      (settle opened current state).diagnostic = true ∧
      (settle opened current state).logged = true ∧
      (settle opened current state).reason.isSome = true := by
  cases state <;> by_cases h : current = opened <;> simp [settle, terminal, h]

theorem no_stale_result_is_returned (opened current : Option Nat) (state : SessionState) :
    (terminal state = true ∨ current ≠ opened) →
      (settle opened current state).usable = false := by
  cases state <;> by_cases h : current = opened <;> simp [settle, terminal, h]

example : (settleBefore (some 0) (some 1) .running).usable = true := by decide
theorem before_generation_check_returns_obsolete :
    (settleBefore (some 0) (some 1) .running).usable = true := by decide

end RuntimeResultFence
end SyrusModel
