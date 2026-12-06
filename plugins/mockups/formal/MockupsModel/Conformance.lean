import MockupsModel.LiteralEdit
import SyrusModel.Oracle.Protocol

/-!
# The mockups decisions as oracle models (formal/ORACLE.md)

Served by `mockups_oracle` (`MockupsModel.Oracle`). Each model's answer is
the model's own definition; `formal/regenerate-fixtures` writes
`plugins/mockups/formal/fixtures/<name>.json`, which the specs under
`plugins/mockups/spec/formal/` compare with the Ruby.
-/

namespace MockupsModel
namespace Conformance

open Lean SyrusModel.Oracle
open LiteralEdit (C)

/-! ## `literal_edit`: `Mockups::ScratchDirectory#edit` -/

def charTable : List (C × Char) := [(.a, 'a'), (.bs, '\\'), (.zero, '0')]

def encode (xs : List C) : String :=
  String.ofList (xs.filterMap fun c => (charTable.find? (·.1 == c)).map (·.2))

def decode (s : String) : Except String (List C) :=
  s.toList.mapM fun ch => match charTable.find? (·.2 == ch) with
    | some (c, _) => pure c
    | none => throw s!"character {repr ch} is outside the model's alphabet"

structure LiteralEditInput where
  /-- The file's text before the edit. -/
  content : String
  old_string : String
  new_string : String
  replace_all : Bool
  deriving ToJson, FromJson

structure LiteralEditOutput where
  /-- `written`, or the refusal: `empty_old`, `not_found`, `ambiguous`. -/
  result : String
  /-- The file's text after the call (unchanged on a refusal). -/
  written : String
  /-- The count `edit` returns, or the occurrences an ambiguous edit names. -/
  count : Nat
  deriving ToJson, FromJson

def literalEditAnswer (i : LiteralEditInput) : Except String LiteralEditOutput := do
  let xs ← decode i.content
  let old ← decode i.old_string
  let new ← decode i.new_string
  pure <| match LiteralEdit.edit xs old new i.replace_all with
    | .emptyOld => ⟨"empty_old", i.content, 0⟩
    | .notFound => ⟨"not_found", i.content, 0⟩
    | .ambiguous n => ⟨"ambiguous", i.content, n⟩
    | .written t n => ⟨"written", encode t, n⟩

/-- As `LiteralEdit.edit` over `editCases`. -/
def literalEdit : Model :=
  Model.ofPartial "literal_edit" .fixture literalEditAnswer
    (LiteralEdit.editCases.map fun (xs, o, n, all) => ⟨encode xs, encode o, encode n, all⟩)

/-- The mockups models, in fixture order. -/
def models : List Model := [literalEdit]

#guard models.map (·.fixtureInputs.length) == [40 * (2 + 12 * 13 * 2)]
#guard (LiteralEdit.editCases.all fun (xs, _, _, _) => (decode (encode xs)).toOption == some xs)
-- The bug's case: `\\` is written as two backslashes, not one.
#guard (literalEdit.answer (toJson ({ content := "a", old_string := "a", new_string := "\\\\", replace_all := false } : LiteralEditInput))).toOption ==
  some (toJson ({ result := "written", written := "\\\\", count := 1 } : LiteralEditOutput))
#guard (literalEdit.answer (toJson ({ content := "&", old_string := "a", new_string := "", replace_all := false } : LiteralEditInput))).toOption.isNone

end Conformance
end MockupsModel
