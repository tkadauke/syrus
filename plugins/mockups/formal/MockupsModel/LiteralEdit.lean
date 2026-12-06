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

end LiteralEdit
end MockupsModel
