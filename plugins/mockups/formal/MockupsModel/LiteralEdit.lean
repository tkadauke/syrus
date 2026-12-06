/-!
# The mockup edit tool writes new_string literally (F238)

`Mockups::ScratchDirectory#edit` replaces one occurrence of `old_string`
(or all, with `replace_all`) with `new_string`, the same contract as the
harness's own Edit tool. It passed `new_string` as the replacement argument
of `String#sub`/`#gsub`, which reads backslash sequences in it: `\0` and
`\&` insert the match, `\\` becomes one backslash. A mockup's JavaScript or
regex text was written altered (`before_backslash_altered`). It now uses the
block form, which inserts the string as is.

Proved for every file, `old_string` and `new_string` of up to three
characters over a letter, a backslash and a zero (no `old_string` empty):
a single replacement yields the text before the first match, `new_string`
exactly, and the rest (`single_is_literal`), and the result keeps the
file's other characters (`only_the_match_changes`).

`edit` is the whole decision past the path checks: the empty, missing and
ambiguous refusals, and `replace_all` (`gsub` in its block form). A single
edit writes `subLiteral` (`edit_single_writes_subLiteral`), and
`replace_all` changes only its matches (`replace_all_only_matches_change`).
The `literal_edit` oracle model (`Conformance`) serves it to the Ruby.
-/

namespace MockupsModel
namespace LiteralEdit

inductive C where | a | bs | zero deriving DecidableEq, Repr

/-- Index of the first occurrence of `pat` in `xs`. -/
def find? (xs pat : List C) : Option Nat :=
  (List.range (xs.length + 1)).find? fun i => (xs.drop i).take pat.length == pat && pat.length + i ≤ xs.length

/-- `sub(old) { new }`: literal. -/
def subLiteral (xs old new : List C) : List C :=
  match find? xs old with
  | some i => xs.take i ++ new ++ xs.drop (i + old.length)
  | none => xs

/-- `sub(old, new)`: Ruby expands `\0` to the match and `\\` to `\`. -/
def expand (m : List C) : List C → List C
  | [] => []
  | .bs :: .zero :: rest => m ++ expand m rest
  | .bs :: .bs :: rest => .bs :: expand m rest
  | c :: rest => c :: expand m rest

def subInterpreted (xs old new : List C) : List C :=
  match find? xs old with
  | some i => xs.take i ++ expand old new ++ xs.drop (i + old.length)
  | none => xs

def strs : Nat → List (List C)
  | 0 => [[]]
  | n + 1 => [] :: (strs n).flatMap fun s => [C.a, .bs, .zero].map (· :: s)

def cases : List (List C × List C × List C) :=
  (strs 3).flatMap fun xs => ((strs 3).filter (· ≠ [])).flatMap fun o => (strs 3).map fun n => (xs, o, n)

theorem single_is_literal :
    cases.all (fun (xs, o, n) => match find? xs o with
      | some i => subLiteral xs o n == xs.take i ++ n ++ xs.drop (i + o.length)
      | none => subLiteral xs o n == xs) = true := by native_decide

theorem only_the_match_changes :
    cases.all (fun (xs, o, n) => match find? xs o with
      | some _ => (subLiteral xs o n).length + o.length == xs.length + n.length
      | none => true) = true := by native_decide

theorem before_backslash_altered :
    subInterpreted [.a] [.a] [.bs, .bs] = [.bs] ∧ subLiteral [.a] [.a] [.bs, .bs] = [.bs, .bs] := by native_decide

/-! ## The whole edit: `ScratchDirectory#edit` past its path checks

`String#scan` counts non-overlapping occurrences left to right, and
`gsub(old) { new }` replaces each of them literally. Both walk the file
once, so `xs.length + 1` steps suffice (`old` is never empty there). -/

/-- Occurrences of `old` in `xs`, as `xs.scan(old).length`. -/
def countAux : Nat → List C → List C → Nat
  | 0, _, _ => 0
  | f + 1, xs, old => match find? xs old with
    | some i => 1 + countAux f (xs.drop (i + old.length)) old
    | none => 0

def count (xs old : List C) : Nat := countAux (xs.length + 1) xs old

/-- `gsub(old) { new }`: every occurrence, literally. -/
def subAllAux : Nat → List C → List C → List C → List C
  | 0, xs, _, _ => xs
  | f + 1, xs, old, new => match find? xs old with
    | some i => xs.take i ++ new ++ subAllAux f (xs.drop (i + old.length)) old new
    | none => xs

def subAllLiteral (xs old new : List C) : List C := subAllAux (xs.length + 1) xs old new

/-- What `edit` does with a file's text: refuse, or write a new text and
report how many replacements it made. -/
inductive Outcome where
  | emptyOld
  | notFound
  | ambiguous (occurrences : Nat)
  | written (text : List C) (replacements : Nat)
  deriving DecidableEq, Repr

def edit (xs old new : List C) (replaceAll : Bool) : Outcome :=
  if old = [] then .emptyOld
  else
    let n := count xs old
    if n = 0 then .notFound
    else if 1 < n && !replaceAll then .ambiguous n
    else if replaceAll then .written (subAllLiteral xs old new) n
    else .written (subLiteral xs old new) 1

/-- The conformance domain: files of up to three characters, `old_string`
of one or two, `new_string` of up to two, either mode. Two characters
already hold every backslash sequence the alphabet can spell. An empty
`old_string` is refused before `new_string` is read, so it appears once
per file and mode. -/
def editCases : List (List C × List C × List C × Bool) :=
  (strs 3).flatMap fun xs =>
    ([false, true].map fun all => (xs, [], [], all)) ++
    (((strs 2).filter (· ≠ [])).flatMap fun o => (strs 2).flatMap fun n =>
      [false, true].map fun all => (xs, o, n, all))

/-- A single edit writes `subLiteral` exactly when the match is unique, so
`single_is_literal` is about what `edit` writes. -/
theorem edit_single_writes_subLiteral :
    editCases.all (fun (xs, o, n, _) => o == [] ||
      (match edit xs o n false with
       | .written t k => count xs o == 1 && t == subLiteral xs o n && k == 1
       | .ambiguous k => 1 < count xs o && k == count xs o
       | .notFound => count xs o == 0
       | .emptyOld => false)) = true := by native_decide

/-- `replace_all` keeps every other character: each of the `n` matches
trades `old`'s length for `new`'s, and nothing else changes. -/
theorem replace_all_only_matches_change :
    editCases.all (fun (xs, o, n, _) => match edit xs o n true with
      | .written t k => t.length + k * o.length == xs.length + k * n.length
      | _ => true) = true := by native_decide

/-- The interpreted replacement still differs under `replace_all`. -/
theorem replace_all_backslash_literal :
    edit [.a, .a] [.a] [.bs, .bs] true = .written [.bs, .bs, .bs, .bs] 2 := by native_decide

end LiteralEdit
end MockupsModel
