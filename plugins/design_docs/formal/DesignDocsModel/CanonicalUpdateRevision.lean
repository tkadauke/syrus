/-!
# Canonical updates only apply to the revision they observed

This models `DesignDocs::Update#apply_canonical_update` while its design-doc
row lock is held. A revision is an abstract natural number: canonical updates,
suggestion accepts, autosaves, and admin updates all advance it when they
change the canonical body or metadata. Since the row lock serializes those
writers, every schedule is a list of requests processed in lock-acquisition
order.

`applyBefore` models the former optional guard: a request without a
`base_revision` applied blindly. `apply` models the required guard. The proof
is over every revision, request, writer kind, and serialized interleaving: an
applied canonical update always names the revision immediately before it, so
it never overwrites a revision it did not observe. The revision abstraction
assumes the Ruby SHA-256 canonical revision changes whenever any canonical
field changes.
-/

namespace DesignDocsModel
namespace CanonicalUpdateRevision

inductive Writer where
  | canonicalUpdate
  | suggestionAccept
  | autosave
  | adminUpdate
  deriving DecidableEq, Repr

structure Request where
  writer : Writer
  baseRevision : Option Nat
  deriving DecidableEq, Repr

structure Result where
  applied : Bool
  revision : Nat
  deriving DecidableEq, Repr

/-- The former Ruby behavior: an absent base revision bypassed the check. -/
def applyBefore (current : Nat) (request : Request) : Result :=
  if request.baseRevision.isNone || request.baseRevision = some current then
    { applied := true, revision := current + 1 }
  else
    { applied := false, revision := current }

/-- The locked Ruby decision after requiring a matching base revision. -/
def apply (current : Nat) (request : Request) : Result :=
  if request.baseRevision = some current then
    { applied := true, revision := current + 1 }
  else
    { applied := false, revision := current }

/-- A serialized schedule, retaining each request and the revision it saw
when it acquired the row lock. -/
def run : Nat → List Request → List (Nat × Request × Result)
  | _, [] => []
  | current, request :: rest =>
      let result := apply current request
      (current, request, result) :: run result.revision rest

/-- Every applied request in every writer schedule names the exact revision
that existed when it acquired the lock. -/
theorem applied_only_to_observed_revision
    (initial : Nat) (requests : List Request)
    (entry : Nat × Request × Result)
    (member : entry ∈ run initial requests) :
    entry.2.2.applied = true → entry.2.1.baseRevision = some entry.1 := by
  induction requests generalizing initial with
  | nil => simp [run] at member
  | cons request rest ih =>
      simp only [run, List.mem_cons] at member
      rcases member with rfl | member
      · intro applied
        unfold apply at applied
        split at applied <;> simp_all
      · exact ih _ member

/-- Before the fix, an update without a base revision overwrote revision 2. -/
theorem before_missing_base_overwrites_unseen_revision :
    let request := { writer := Writer.canonicalUpdate, baseRevision := none }
    (applyBefore 2 request).applied = true ∧
      request.baseRevision ≠ some 2 ∧
      (applyBefore 2 request).revision = 3 := by
  decide

end CanonicalUpdateRevision
end DesignDocsModel
