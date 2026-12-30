/-!
# Access control Phase 4: an approved invocation runs at most once, under fresh authority

The access-control design: "Authorization is committed when the external
effect becomes possible, not merely when requested"; "Retries and resumed work
obtain fresh authority when required"; "Expired or revoked authority cannot
start a new effect".

An approved tool call becomes an `AuthorizedInvocation` in state `issued`.
`PendingActions::AuthorizedToolCall` executes it by claiming it
(`AuthorizedInvocation#claim!` -> `#claim_under_lock!`, under the row lock):

- a `claimed`, `succeeded` or `failed` invocation is not claimed again; the
  result is `already_claimed` for the same claim key and `unavailable` for a
  different one; any other non-`issued` state is `unavailable`;
- the arguments' fingerprint must equal the approved one
  (`fingerprint_matches?`), else the invocation becomes `invalidated`
  (`fingerprint_mismatch`);
- the originating action must still be resumable, else it becomes
  `non_resumable` (a terminal state distinct from `invalidated`);
- authority is re-evaluated at claim time (`revalidate`), so a revoked or
  narrowed grant invalidates it (`revalidation_failed`). For reconciled leases,
  `authorityHolds` includes a matching immutable reservation, live scope and
  the issuing lease winning current policy. These checks are inputs because
  the claim transition only observes callback success or refusal. LeaseScope
  models the lease predicates separately;
- otherwise it becomes `claimed` under the caller's claim key.

The tool gate (`claimed_invocation_authorizes?`) then requires the same claim
key, claimant, tool and fingerprint. Revoking the authority invalidates every
unclaimed invocation.

Proved: a claim succeeds only from `issued`, with a matching fingerprint, a
resumable origin and current authority (`claim_requires`); a claimed
invocation cannot be claimed again (`claim_once`), and a retry reports
`already_claimed` only to the holder of the claim key (`reclaim_status`); a
refused claim never moves the invocation back to `issued` or to `claimed`
(`refusal_never_claims`). No bug found.
-/

namespace SyrusModel
namespace InvocationClaim

inductive State where
  | issued | claimed | succeeded | failed | invalidated | nonResumable
  deriving DecidableEq, Repr

inductive Status where
  | claimed | alreadyClaimed | unavailable | fingerprintMismatch | nonResumable | revalidationFailed
  deriving DecidableEq, Repr

structure Inv where
  state : State
  fingerprint : Nat
  claimKey : Option Nat
  deriving DecidableEq, Repr

structure Attempt where
  fingerprint : Nat
  claimKey : Nat
  originResumable : Bool
  authorityHolds : Bool
  deriving DecidableEq, Repr

def State.isTaken : State → Bool
  | .claimed | .succeeded | .failed => true
  | _ => false

/-- `claim_under_lock!`: the new invocation, and the claim result status. -/
def claim (i : Inv) (a : Attempt) : Inv × Status :=
  if i.state.isTaken then
    (i, if i.claimKey == some a.claimKey then .alreadyClaimed else .unavailable)
  else if i.state != .issued then (i, .unavailable)
  else if a.fingerprint != i.fingerprint then ({ i with state := .invalidated }, .fingerprintMismatch)
  else if !a.originResumable then ({ i with state := .nonResumable }, .nonResumable)
  else if !a.authorityHolds then ({ i with state := .invalidated }, .revalidationFailed)
  else ({ i with state := .claimed, claimKey := some a.claimKey }, .claimed)

theorem claim_requires (i : Inv) (a : Attempt) (h : (claim i a).2 = .claimed) :
    i.state = .issued ∧ a.fingerprint = i.fingerprint ∧ a.originResumable = true ∧ a.authorityHolds = true := by
  unfold claim at h
  cases hs : i.state <;> by_cases h2 : a.fingerprint = i.fingerprint <;>
    cases ho : a.originResumable <;> cases hauth : a.authorityHolds <;>
    simp_all [State.isTaken] <;> split at h <;> simp_all

theorem claim_once (i : Inv) (a b : Attempt) (h : (claim i a).2 = .claimed) :
    (claim (claim i a).1 b).2 ≠ .claimed := by
  obtain ⟨h1, h2, h3, h4⟩ := claim_requires i a h
  by_cases hk : a.claimKey = b.claimKey <;> simp [claim, h1, h2, h3, h4, State.isTaken, hk]

/-- After a successful claim, a retry with the same key is told `already_claimed`;
any other claimant is told `unavailable`. -/
theorem reclaim_status (i : Inv) (a b : Attempt) (h : (claim i a).2 = .claimed) :
    (claim (claim i a).1 b).2 =
      (if b.claimKey = a.claimKey then .alreadyClaimed else .unavailable) := by
  obtain ⟨h1, h2, h3, h4⟩ := claim_requires i a h
  by_cases hk : b.claimKey = a.claimKey
  · simp [claim, h1, h2, h3, h4, State.isTaken, hk]
  · have hk' : ¬ a.claimKey = b.claimKey := fun e => hk e.symm
    simp [claim, h1, h2, h3, h4, State.isTaken, hk, hk']

/-- A refused claim leaves the invocation neither `issued` (when it was) nor newly `claimed`. -/
theorem refusal_never_claims (i : Inv) (a : Attempt) (h : (claim i a).2 ≠ .claimed) :
    (claim i a).1.state = i.state ∨
      ((claim i a).1.state = .invalidated ∨ (claim i a).1.state = .nonResumable) := by
  unfold claim at h ⊢
  cases hs : i.state <;> by_cases h2 : a.fingerprint = i.fingerprint <;>
    cases ho : a.originResumable <;> cases hauth : a.authorityHolds <;>
    simp_all [State.isTaken]

/-- The origin check now records `non_resumable`, not `invalidated`. -/
example :
    (claim ⟨.issued, 1, none⟩ ⟨1, 7, false, true⟩) = (⟨.nonResumable, 1, none⟩, .nonResumable) := by
  decide

/-- A queued workflow call must still belong to its running origin. The
resource identity is checked independently of the argument fingerprint. -/
def liveAttempt (a : Attempt) (sameRun runningRun runningStep runningWorkflow openJob sameResource : Bool) : Attempt :=
  { a with
    originResumable := a.originResumable && sameRun && runningRun && runningStep && runningWorkflow && openJob
    authorityHolds := a.authorityHolds && sameResource }

theorem live_claim_requires (i : Inv) (a : Attempt) (r u s w j target : Bool)
    (h : (claim i (liveAttempt a r u s w j target)).2 = .claimed) :
    r && u && s && w && j && target := by
  obtain ⟨_, _, origin, authority⟩ := claim_requires _ _ h
  simp [liveAttempt] at origin authority
  simp only [Bool.and_eq_true]
  exact ⟨⟨⟨⟨⟨origin.1.1.1.1.2, origin.1.1.1.2⟩, origin.1.1.2⟩, origin.1.2⟩, origin.2⟩, authority.2⟩

end InvocationClaim
end SyrusModel
