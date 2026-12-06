import GithubHostModel.FileAnswer
import SyrusModel.Oracle.Protocol

/-!
# The github_host decisions as oracle models (formal/ORACLE.md)

Served by `github_host_oracle` (`GithubHostModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/github_host/formal/fixtures/<name>.json`, which the specs under
`plugins/github_host/spec/formal/` compare with the Ruby.
-/

namespace GithubHostModel
namespace Conformance

open Lean SyrusModel.Oracle SyrusModel.GithubFileAnswer

/-! ## `github_host_file_answer`: `GithubHost::ContentProvider#read` -/

def repoTable : List (Repo × String) :=
  [(.reachable, "reachable"), (.unreachable, "unreachable"), (.unknownCommit, "unknown_commit")]

def truthTable : List (Truth × String) := [(.present, "present"), (.absent, "absent")]

def chainTable : List (FileAnswer.ChainAnswer × String) :=
  [(.answered, "answered"), (.notFound, "not_found"), (.fallsThrough, "falls_through")]

def name {α : Type} [BEq α] (table : List (α × String)) (a : α) : String :=
  ((table.find? (·.1 == a)).map (·.2)).getD ""

structure FileAnswerInput where
  /-- What GitHub can see: the commit, an unknown ref, or a repository the
  credentials cannot see. -/
  repo : String
  /-- Whether the commit really has a file at the path. -/
  truth : String
  deriving ToJson, FromJson

structure FileAnswerOutput where
  /-- What the content chain sees: a blob, a final "not found", or an error
  that falls through to the next provider. -/
  chain : String
  deriving ToJson, FromJson

def fileAnswerAnswer (i : FileAnswerInput) : Except String FileAnswerOutput := do
  let r ← enumFromJson "repo" repoTable (toJson i.repo)
  let t ← enumFromJson "truth" truthTable (toJson i.truth)
  pure { chain := name chainTable (FileAnswer.provider (answer r t)) }

/-- As `FileAnswer.provider (answer r t)`, over every repository state and
truth. -/
def fileAnswer : Model :=
  Model.ofPartial "github_host_file_answer" .fixture fileAnswerAnswer
    (repos.flatMap fun r => truths.map fun t => ⟨name repoTable r, name truthTable t⟩)

/-- The github_host models, in fixture order. -/
def models : List Model := [fileAnswer]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [6]
-- Every answer has a name.
#guard repos.all fun r => truths.all fun t => name chainTable (FileAnswer.provider (answer r t)) != ""
-- Only a reachable commit without the file is a final "not found".
#guard (fileAnswer.answer (toJson ({ repo := "unreachable", truth := "absent" } : FileAnswerInput))).toOption ==
  some (toJson ({ chain := "falls_through" } : FileAnswerOutput))
#guard (fileAnswer.answer (toJson ({ repo := "reachable", truth := "absent" } : FileAnswerInput))).toOption ==
  some (toJson ({ chain := "not_found" } : FileAnswerOutput))
#guard (fileAnswer.answer (toJson ({ repo := "nope", truth := "absent" } : FileAnswerInput))).toOption.isNone

end Conformance
end GithubHostModel
