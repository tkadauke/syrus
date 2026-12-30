import SyrusModel.RuntimeAbortBarrier

/-!
# Runtime provider results are fenced by generation, lease, and lifecycle

This extends the operation-lease protocol in `RuntimeAbortBarrier` with the
result-handling part of `Mcp::Tools::RuntimeSessionToolSupport#with_provider_call`
and models `RuntimeSessions::ResultFence#settle`. A provider result remembers
the runtime operation id and, for leased input, the exact active agent lease
current when its call was admitted. At settlement the Ruby reloads the
authoritative session: terminal state wins, then a changed operation
generation, then a changed/ended lease. Only equal identities on a nonterminal
session are usable. For a workflow screenshot this guards both returning the
image to the reviewer and committing it as evidence. A provider error can
still prevent the commit after settlement.

Proved over every session state and optional pair of operation and lease ids: a
result is usable exactly when its generation and lease are still current and
the session is not terminal (`usable_iff_current_and_live`); every other result
is diagnostic and logged (`every_rejection_is_diagnostic`,
`no_stale_result_is_returned`). Both identity checks are load-bearing: without
them, an older operation result or a result authorized by an aborted/replaced
lease can be returned (`before_generation_check_returns_obsolete`,
`before_lease_check_returns_takeover`). `aborted_lease_result_is_rejected`
connects settlement to the existing abort model's successful lease revocation.

`settle` is the linearization point. The session can legitimately stop after
that reload and before the MCP response is delivered; no lock can make the
already-produced response and every future lifecycle transition atomic. This
is harmless under the Ruby contract: the theorem is about authoritative state
when the fence checks, while a stop ordered before that check is rejected.
This model's exhaustive fixture bounds each optional identity to none, 0, or 1
(405 combinations with five session states); the theorems quantify over all
natural-number identities.
-/

namespace SyrusModel
namespace RuntimeResultFence

inductive SessionState where
  | starting | running | failed | stopping | stopped
  deriving DecidableEq, Repr

inductive Reason where
  | sessionTerminal | operationGenerationChanged | controlLeaseChanged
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

/-- `ResultFence#settle`; operation generation and the separately captured
authorizing lease must both remain current. -/
def settle (openedOperation currentOperation openedLease currentLease : Option Nat)
    (state : SessionState) : Verdict :=
  if terminal state then
    ⟨false, some .sessionTerminal, true, true⟩
  else if currentOperation != openedOperation then
    ⟨false, some .operationGenerationChanged, true, true⟩
  else if currentLease != openedLease then
    ⟨false, some .controlLeaseChanged, true, true⟩
  else
    ⟨true, none, false, false⟩

/-- The unsafe predecessor: checking terminal state but neither identity. -/
def settleBefore (_openedOperation _currentOperation _openedLease _currentLease : Option Nat)
    (state : SessionState) : Verdict :=
  if terminal state then ⟨false, some .sessionTerminal, true, true⟩
  else ⟨true, none, false, false⟩

theorem usable_iff_current_and_live (openedOperation currentOperation openedLease currentLease : Option Nat)
    (state : SessionState) :
    (settle openedOperation currentOperation openedLease currentLease state).usable = true ↔
      terminal state = false ∧ currentOperation = openedOperation ∧ currentLease = openedLease := by
  cases state <;> by_cases ho : currentOperation = openedOperation <;>
    by_cases hl : currentLease = openedLease <;> simp [settle, terminal, ho, hl]

theorem every_rejection_is_diagnostic (openedOperation currentOperation openedLease currentLease : Option Nat)
    (state : SessionState) :
    (settle openedOperation currentOperation openedLease currentLease state).usable = false →
      (settle openedOperation currentOperation openedLease currentLease state).diagnostic = true ∧
      (settle openedOperation currentOperation openedLease currentLease state).logged = true ∧
      (settle openedOperation currentOperation openedLease currentLease state).reason.isSome = true := by
  cases state <;> by_cases ho : currentOperation = openedOperation <;>
    by_cases hl : currentLease = openedLease <;> simp [settle, terminal, ho, hl]

theorem no_stale_result_is_returned (openedOperation currentOperation openedLease currentLease : Option Nat)
    (state : SessionState) :
    (terminal state = true ∨ currentOperation ≠ openedOperation ∨ currentLease ≠ openedLease) →
      (settle openedOperation currentOperation openedLease currentLease state).usable = false := by
  cases state <;> by_cases ho : currentOperation = openedOperation <;>
    by_cases hl : currentLease = openedLease <;> simp [settle, terminal, ho, hl]

theorem before_generation_check_returns_obsolete :
    (settleBefore (some 0) (some 1) none none .running).usable = true := by decide

theorem before_lease_check_returns_takeover :
    (settleBefore none none (some 0) (some 1) .running).usable = true := by decide

/-- A successful abort in the existing operation model ends the authorizing
lease; settlement rejects that result even though its generation is current. -/
theorem aborted_lease_result_is_rejected :
    let afterAbort := RuntimeAbortBarrier.run true false RuntimeAbortBarrier.init RuntimeAbortBarrier.abort
    afterAbort.leaseActive = false ∧
      (settle none none (some 0) none .running).usable = false := by decide

end RuntimeResultFence
end SyrusModel
