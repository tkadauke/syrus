/-!
# Accepting a suggestion only over its original text

This models the body as it exists while the design doc and suggestion row
locks are held. `current` may differ from `original` because another accept,
a canonical update, or an autosave changed the body before review acquired
those locks. The model covers both marked suggestions and
`accept_unmarked_autosave_range`.

It proves over lists of every length that an accepted replacement was made
over exactly `original`, while a mismatch is stale and leaves the visible
body unchanged. `rangeValid` means the markers locate a marked range, or the
unmarked autosave's creation-time full-body digest still matches.
-/

namespace DesignDocsModel
namespace AcceptOriginal

inductive ReviewState where
  | accepted
  | stale
  deriving DecidableEq, Repr

structure ReviewResult where
  state : ReviewState
  body : List Nat
  replaced : Option (List Nat)
  deriving DecidableEq, Repr

/-- The common decision in `accept` and `accept_unmarked_autosave_range` after
the current selected text has been read from the locked body. -/
def review (rangeValid : Bool) (pre current post original proposed : List Nat) : ReviewResult :=
  if rangeValid && current = original then
    { state := .accepted, body := pre ++ proposed ++ post, replaced := some current }
  else
    { state := .stale, body := pre ++ current ++ post, replaced := none }

/-- Before the staleness guard, a changed range could be overwritten. -/
def reviewBefore (pre current post proposed : List Nat) : ReviewResult :=
  { state := .accepted, body := pre ++ proposed ++ post, replaced := some current }

/-- An accepted suggestion always replaces the text it was made against. -/
theorem accepted_replaced_original
    (pre current post original proposed : List Nat)
    (rangeValid : Bool)
    (h : (review rangeValid pre current post original proposed).state = .accepted) :
    (review rangeValid pre current post original proposed).replaced = some original := by
  unfold review at h ⊢
  split <;> rename_i same
  · cases rangeValid <;> simp_all
  · simp [same] at h

/-- Changed text is stale and the visible body is unchanged. -/
theorem changed_is_stale_and_unchanged
    (pre current post original proposed : List Nat)
    (h : current ≠ original) :
    review true pre current post original proposed =
      { state := .stale, body := pre ++ current ++ post, replaced := none } := by
  simp [review, h]

/-- Without the guard, a suggestion made against `a` accepts over `b`. -/
theorem before_accepts_changed_text :
    (reviewBefore [] [1] [] [0]).state = .accepted ∧
    (reviewBefore [] [1] [] [0]).replaced ≠ some [0] := by
  decide

end AcceptOriginal
end DesignDocsModel
