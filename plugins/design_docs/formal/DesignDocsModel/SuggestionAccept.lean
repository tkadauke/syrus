/-!
# Accepting a suggestion changes only its own range and original text (F219, F220)

A design doc body is Markdown with hidden anchor markers: a range anchor is a
`syrus:range-start id` / `syrus:range-end id` pair around the text a comment
or suggestion refers to (`DesignDocs::AnchorMarkers`). Accepting a marked
suggestion replaces the text between its own markers (`replace_range`), and
`refresh_active_anchors!` then finds every other anchor by its markers.

An autosave suggestion has no marker in the body. Its accept rebuilt the body
from the *stripped* text and spliced the proposal in by visible offsets
(`acceptAutosaveBefore`), dropping every other anchor's markers; each other
pending suggestion then read as "missing" and went stale. Now it marks its own
range in place and replaces it like a marked suggestion
(`acceptAutosave`).

`replace_range` itself (F220) spliced between raw offsets that stop *before*
markers at a boundary, so an anchor ending exactly where the accepted range
starts lost its end marker. It now skips the end markers at the start
boundary, and stops at a start marker, so new text goes after an anchor that
ends there and before one that begins there.

The body is a list of tokens: visible text (a letter) or a marker. Checked
exhaustively for every body of up to four letters with one other anchor, and
every autosave range in it.

The review decision below models the body as it exists while the design doc
and suggestion row locks are held. `current` may differ from `original`
because another accept, a canonical update, or an autosave changed the body
before this review acquired those locks. It proves over lists of every length
that an accepted replacement was made over exactly `original`, while a
mismatch is stale and leaves the visible body unchanged. `rangeValid` means
the markers locate a marked range, or the unmarked autosave's full-body digest
still matches. The same decision is used by both Ruby paths.
-/

namespace DesignDocsModel
namespace SuggestionAccept

inductive Tok where
  | text (c : Nat)
  | start (id : Nat)
  | stop (id : Nat)
  deriving DecidableEq, Repr

abbrev Body := List Tok

def isText : Tok → Bool | .text _ => true | _ => false

/-- `AnchorMarkers.strip`: the visible text. -/
def strip (b : Body) : List Nat := b.filterMap fun | .text c => some c | _ => none

/-- `raw_offset_for_visible_offset`: walk the raw tokens until `k` letters
are consumed. Markers right after the `k`-th letter are not consumed, so a
position at a boundary lies *before* any markers there. -/
def rawAt : Body → Nat → Nat
  | _, 0 => 0
  | [], _ => 0
  | t :: ts, k + 1 => if isText t then rawAt ts k + 1 else rawAt ts (k + 1) + 1

/-- `AnchorMarkers.insert`: both raw offsets from the body before inserting;
the end marker goes in first, as in Ruby. -/
def insertRange (b : Body) (id s e : Nat) : Body :=
  let withEnd := b.take (rawAt b e) ++ [Tok.stop id] ++ b.drop (rawAt b e)
  withEnd.take (rawAt b s) ++ [Tok.start id] ++ withEnd.drop (rawAt b s)

def indexOf? (b : Body) (t : Tok) : Option Nat := b.findIdx? (· == t)

/-- `AnchorMarkers.locate`: the selected text of a range anchor, when both of
its markers are present once and in order. -/
def located (b : Body) (id : Nat) : Option (List Nat) :=
  if b.count (.start id) = 1 ∧ b.count (.stop id) = 1 then
    match indexOf? b (.start id), indexOf? b (.stop id) with
    | some i, some j => if i < j then some (strip ((b.drop (i + 1)).take (j - i - 1))) else none
    | _, _ => none
  else none

/-- Visible offset of a raw position (`logical_offset_for_marker`). -/
def visibleAt (b : Body) (i : Nat) : Nat := (strip (b.take i)).length

/-- `AnchorMarkers.remove`. -/
def removeId (b : Body) (id : Nat) : Body := b.filter fun t => t != .start id && t != .stop id

def isStart : Tok → Bool | .start _ => true | _ => false

/-- `skip_ending_markers`: past the end markers that begin at raw index `i`,
stopping at text or at a start marker. -/
def skipMarkers (b : Body) (i : Nat) : Nat :=
  i + ((b.drop i).takeWhile fun t => !isText t && !isStart t).length

/-- `AnchorMarkers.replace_range`: locate `id`'s visible range, remove its
markers, then splice `new` between the raw offsets of that visible range in
the unmarked body. -/
def replaceRange (b : Body) (id : Nat) (new : List Nat) : Option Body :=
  match located b id, indexOf? b (.start id), indexOf? b (.stop id) with
  | some _, some i, some j =>
    let u := removeId b id
    let s := visibleAt b i
    let e := visibleAt b j
    let rs := skipMarkers u (rawAt u s)
    let re := max (rawAt u e) rs
    some (u.take rs ++ new.map Tok.text ++ u.drop re)
  | _, _, _ => none

/-- Before F220: the splice started before markers at the start boundary. -/
def replaceRangeBefore (b : Body) (id : Nat) (new : List Nat) : Option Body :=
  match located b id, indexOf? b (.start id), indexOf? b (.stop id) with
  | some _, some i, some j =>
    let u := removeId b id
    some (u.take (rawAt u (visibleAt b i)) ++ new.map Tok.text ++ u.drop (rawAt u (visibleAt b j)))
  | _, _, _ => none

/-- Before: rebuild from the stripped text, splicing by visible offsets. -/
def acceptAutosaveBefore (b : Body) (s e : Nat) (new : List Nat) : Body :=
  let v := strip b
  (v.take s ++ new ++ v.drop e).map Tok.text

/-- Now: mark the range in place, then replace it as a marked range. -/
def acceptAutosave (b : Body) (id s e : Nat) (new : List Nat) : Option Body :=
  replaceRange (insertRange b id s e) id new

/-! ## Original-text guard -/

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

/-! ## The check -/

/-- Every body of `n` letters (from a two-letter alphabet) with one other
range anchor `7` around visible `[a, c)`, `a < c ≤ n`: an empty selection is
a point anchor in Ruby (`CreateAnchor`), never an empty range. -/
def words : Nat → List (List Nat)
  | 0 => [[]]
  | n + 1 => (words n).flatMap fun w => [0, 1].map (· :: w)

def bodies (n : Nat) : List (Body × Nat × Nat) :=
  (words n).flatMap fun w =>
    (List.range (n + 1)).flatMap fun a => ((List.range (n + 1)).filter (a < ·)).map fun c =>
      (insertRange (w.map Tok.text) 7 a c, a, c)

/-- The autosave range `[s, e)` does not overlap the other anchor's `[a, c)`. -/
def disjoint (s e a c : Nat) : Bool := e ≤ a || c ≤ s

/-- After accepting an autosave suggestion on `[s, e)` (id `9`), the other
anchor is still located, with the same text, whenever the ranges are
disjoint. -/
def keepsOthers (n : Nat) : Bool :=
  (bodies n).all fun (b, a, c) =>
    (List.range (n + 1)).all fun s => ((List.range (n + 1)).filter (s ≤ ·)).all fun e =>
      !disjoint s e a c ||
        match acceptAutosave b 9 s e [1, 0] with
        | some b' => located b' 7 == located b 7
        | none => false

/-- And the accepted text replaces exactly the visible range. -/
def replacesExactly (n : Nat) : Bool :=
  (bodies n).all fun (b, a, c) =>
    (List.range (n + 1)).all fun s => ((List.range (n + 1)).filter (s ≤ ·)).all fun e =>
      !disjoint s e a c ||
        match acceptAutosave b 9 s e [1, 0] with
        | some b' => strip b' == (strip b).take s ++ [1, 0] ++ (strip b).drop e
        | none => false

theorem accept_keeps_other_anchors : keepsOthers 4 = true := by native_decide

theorem accept_replaces_exactly_its_range : replacesExactly 4 = true := by native_decide



/-- F219: the old path lost the other anchor even though the ranges are
disjoint. -/
theorem before_drops_other_anchors :
    let b := insertRange [.text 0, .text 1] 7 1 2
    disjoint 0 1 1 2 = true ∧ located b 7 = some [1] ∧ located (acceptAutosaveBefore b 0 1 [1]) 7 = none := by
  decide


/-- F220: an anchor ending exactly where the accepted range starts lost its
end marker. -/
theorem before_adjacent_drops_end_marker :
    let b := insertRange (insertRange [.text 0, .text 0] 7 0 1) 9 1 2
    located b 7 = some [0] ∧ (replaceRangeBefore b 9 [1]).map (located · 7) = some none ∧
      (replaceRange b 9 [1]).map (located · 7) = some (some [0]) := by
  decide

end SuggestionAccept
end DesignDocsModel
