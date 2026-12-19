import SyrusModel.RepositoryContentChain
import SyrusModel.Oracle.Protocol

/-! # Repository-content chain oracle (formal/ORACLE.md)

The fixture exhausts every provider list of length zero through three over
every answer kind. Two distinct values and partials make ordering observable.
-/

namespace SyrusModel
namespace Oracle
namespace RepositoryContentChainOracle

open Lean RepositoryContentChain

structure Input where answers : List String deriving ToJson, FromJson
structure Output where result : String deriving ToJson, FromJson, BEq

def answerTable : List (Answer × String) :=
  [(.value 0, "value_0"), (.value 1, "value_1"), (.notFound, "not_found"),
   (.unavailable, "unavailable"), (.unsupported, "unsupported"),
   (.unknownRevision, "unknown_revision"), (.truncated 0, "truncated_0"),
   (.truncated 1, "truncated_1"), (.unexpected, "unexpected")]

def parse (name : String) : Except String Answer :=
  match answerTable.find? (·.2 == name) with
  | some pair => pure pair.1
  | none => throw s!"unknown answer {name}"

def render : Result → String
  | .value value => s!"value_{value}"
  | .raised .notFound => "not_found"
  | .raised .unavailable => "unavailable"
  | .raised .unsupported => "unsupported"
  | .raised .unknownRevision => "unknown_revision"
  | .raised (.truncated fragment) => s!"truncated_{fragment}"
  | .raised .noProvider => "no_provider"

def answer (input : Input) : Except String Output := do
  pure { result := render (chain (← input.answers.mapM parse)) }

def sequences : Nat → List (List String)
  | 0 => [[]]
  | n + 1 => [] :: (sequences n).flatMap fun earlier => answerTable.map fun pair => earlier ++ [pair.2]

def cases : List Input := (sequences 3).map fun answers => ⟨answers⟩

def model : Model := Model.ofPartial "repository_content_chain" .fixture answer cases

#guard cases.length == 820
#guard (answer ⟨["unavailable", "value_1"]⟩).toOption == some ⟨"value_1"⟩
#guard (answer ⟨["truncated_0", "truncated_1", "unsupported"]⟩).toOption == some ⟨"truncated_0"⟩

end RepositoryContentChainOracle

def backfillRModels : List Model := [RepositoryContentChainOracle.model]

end Oracle
end SyrusModel
