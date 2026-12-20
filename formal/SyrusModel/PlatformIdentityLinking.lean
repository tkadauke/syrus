/-!
# Fresh, platform-bound identity linking tokens

`PlatformIdentityLinking.consume` verifies that a token names the platform
which is consuming it, deletes its nonce before inspecting the identity, and
refuses to replace an identity owned by another user.  The model has one token
and one `(platform, external_id)` identity.  User, platform and external-id
values are otherwise arbitrary natural numbers; cryptographic forgery,
verifier/cache failure, database failure, and nonce collisions are outside the
domain.  Those failures return or raise without creating a link in Ruby.

The main theorems quantify over an arbitrary list of consume attempts, not a
bounded enumeration: a token links at most once, only for its signed platform,
and an identity owned by another user never changes owner.
-/

namespace SyrusModel
namespace PlatformIdentityLinking

inductive Outcome where | linked | alreadyLinked | invalid deriving DecidableEq, Repr

structure Token where
  user : Nat
  platform : Nat
  fresh : Bool
  deriving DecidableEq, Repr

structure State where
  token : Token
  /-- Owner of the one identity addressed by the attempts. -/
  owner : Option Nat
  deriving DecidableEq, Repr

structure Attempt where
  platform : Nat
  deriving DecidableEq, Repr

/-- The observable part of `consume`: platform check, atomic nonce deletion,
then the no-rebinding check. -/
def consume (s : State) (a : Attempt) : State × Outcome :=
  if a.platform != s.token.platform then (s, .invalid)
  else if !s.token.fresh then (s, .invalid)
  else
    let spent := { s with token := { s.token with fresh := false } }
    match s.owner with
    | some user =>
      if user != s.token.user then (spent, .alreadyLinked)
      else ({ spent with owner := some s.token.user }, .linked)
    | none => ({ spent with owner := some s.token.user }, .linked)

def run : State → List Attempt → State × Nat
  | s, [] => (s, 0)
  | s, a :: rest =>
    let (next, outcome) := consume s a
    let (last, linked) := run next rest
    (last, linked + if outcome = .linked then 1 else 0)

theorem consume_spends_on_terminal_attempt (s : State) (a : Attempt) :
    (consume s a).2 = .linked ∨ (consume s a).2 = .alreadyLinked →
      (consume s a).1.token.fresh = false := by
  unfold consume
  split <;> simp_all
  split <;> simp_all
  cases h : s.owner <;> simp_all
  split <;> simp_all

theorem consume_links_only_own_platform (s : State) (a : Attempt) :
    (consume s a).2 = .linked → a.platform = s.token.platform := by
  simp [consume]
  split <;> simp_all

theorem spent_never_links (s : State) (a : Attempt) (h : s.token.fresh = false) :
    (consume s a).2 ≠ .linked := by
  simp [consume, h]

theorem run_spent_links_zero (s : State) (attempts : List Attempt)
    (hf : s.token.fresh = false) : (run s attempts).2 = 0 := by
  induction attempts generalizing s with
  | nil => simp [run]
  | cons a rest ih =>
    have hn : (consume s a).2 ≠ .linked := spent_never_links s a hf
    have hf' : (consume s a).1.token.fresh = false := by simp [consume, hf]
    simp [run, hn, ih (consume s a).1 hf']

theorem run_links_at_most_once (s : State) (attempts : List Attempt) :
    (run s attempts).2 ≤ 1 := by
  induction attempts generalizing s with
  | nil => simp [run]
  | cons a rest ih =>
    simp only [run]
    generalize hc : consume s a = pair
    rcases pair with ⟨next, outcome⟩
    simp only
    by_cases hl : outcome = .linked
    · have hf : next.token.fresh = false := by
        have := consume_spends_on_terminal_attempt s a (Or.inl (by simpa [hc] using hl))
        simpa [hc] using this
      have hz : (run next rest).2 = 0 := run_spent_links_zero next rest hf
      simp [hl, hz]
    · simp [hl]
      exact Nat.le_trans (ih next) (by decide)

theorem other_owner_never_moves (s : State) (attempts : List Attempt) (other : Nat)
    (ho : s.owner = some other) (hu : other ≠ s.token.user) :
    (run s attempts).1.owner = some other := by
  induction attempts generalizing s with
  | nil => simpa [run]
  | cons a rest ih =>
    have step_owner : (consume s a).1.owner = some other := by
      unfold consume
      split <;> simp_all
      split <;> simp_all
    have token_user : (consume s a).1.token.user = s.token.user := by
      simp [consume]
      split <;> simp_all
      split <;> simp_all
    simp only [run]
    exact ih (consume s a).1 step_owner (by simpa [token_user] using hu)

/-! The pre-hardening behavior trusted the caller's platform, did not consume
a nonce, and assigned the token user unconditionally.  These concrete
counterexamples retain the reachable violations which motivated the fix. -/
def consumeUnfixed (s : State) (_a : Attempt) : State × Outcome :=
  ({ s with owner := some s.token.user }, .linked)

theorem before_token_reused :
    let s : State := ⟨⟨1, 10, true⟩, none⟩
    (consumeUnfixed (consumeUnfixed s ⟨10⟩).1 ⟨10⟩).2 = .linked := by decide

theorem before_cross_platform_linked :
    let s : State := ⟨⟨1, 10, true⟩, none⟩
    (consumeUnfixed s ⟨20⟩).2 = .linked := by decide

theorem before_other_owner_moved :
    let s : State := ⟨⟨1, 10, true⟩, some 2⟩
    (consumeUnfixed s ⟨10⟩).1.owner = some 1 := by decide

end PlatformIdentityLinking
end SyrusModel
