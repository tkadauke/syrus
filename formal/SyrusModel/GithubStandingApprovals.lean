import Lean

/-!
# Standing GitHub approvals belong to the latest review and current head

This models `GithubReviewApprovals.standing_approvals` after GitHub's reviews
have been sorted by submission time (and response order as its tie-breaker).
`latestFor` overwrites a reviewer's decisive verdict as that ordered schedule
is traversed, exactly as the Ruby hash does. COMMENTED reviews are not
decisive. A latest CHANGES_REQUESTED verdict vetoes every approval.

The theorem is over schedules of arbitrary length: every returned approval is
the reviewer's latest decisive review, approves the current head, and is not
dismissed. The executable fixture uses schedules of at most two reviews; that
bound applies only to conformance enumeration, not to the theorem.
-/

namespace SyrusModel
namespace GithubStandingApprovals

inductive State where
  | approved | changesRequested | dismissed | commented
  deriving DecidableEq, Repr, Lean.ToJson, Lean.FromJson

structure Review where
  reviewer : Nat
  state : State
  currentHead : Bool
  human : Bool
  deriving DecidableEq, Repr, Lean.ToJson, Lean.FromJson

def decisive : State → Bool
  | .approved | .changesRequested | .dismissed => true
  | .commented => false

/-- Latest decisive review for one reviewer in submission order. -/
def latestFor (reviewer : Nat) : List Review → Option Review
  | [] => none
  | review :: rest =>
      match latestFor reviewer rest with
      | some latest => some latest
      | none => if review.reviewer == reviewer && decisive review.state then some review else none

def changesRequested (reviews : List Review) : Bool :=
  reviews.any fun review =>
    latestFor review.reviewer reviews == some review && review.state == .changesRequested

def stands (reviews : List Review) (review : Review) : Bool :=
  !changesRequested reviews &&
    review.state == .approved && review.human && review.currentHead &&
    latestFor review.reviewer reviews == some review

def standingApprovals (reviews : List Review) : List Review :=
  ((reviews.map (·.reviewer)).eraseDups.filterMap fun reviewer => latestFor reviewer reviews)
    |>.filter (stands reviews)

theorem standing_only_when_latest_current_and_not_dismissed
    (reviews : List Review) (review : Review)
    (h : review ∈ standingApprovals reviews) :
    latestFor review.reviewer reviews == some review ∧
      review.currentHead = true ∧ review.state ≠ .dismissed := by
  simp only [standingApprovals, List.mem_filter] at h
  have hs := h.2
  unfold stands at hs
  rw [Bool.and_eq_true] at hs
  rcases hs with ⟨hp, latest⟩
  rw [Bool.and_eq_true] at hp
  rcases hp with ⟨hp, current⟩
  rw [Bool.and_eq_true] at hp
  rcases hp with ⟨hp, _human⟩
  rw [Bool.and_eq_true] at hp
  rcases hp with ⟨_noChanges, approved⟩
  exact ⟨latest, current, by
    intro dismissed
    rw [dismissed] at approved
    simp at approved⟩

end GithubStandingApprovals
end SyrusModel
