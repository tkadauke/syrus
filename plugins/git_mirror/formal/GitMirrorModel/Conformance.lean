import GitMirrorModel.ContentChain
import SyrusModel.Oracle.Protocol

/-!
# The git_mirror decisions as oracle models (formal/ORACLE.md)

Served by `git_mirror_oracle` (`GitMirrorModel.Oracle`). Each model's answer
is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/git_mirror/formal/fixtures/<name>.json`, which the specs under
`plugins/git_mirror/spec/formal/` compare with the Ruby.
-/

namespace GitMirrorModel
namespace Conformance

open Lean SyrusModel.Oracle ContentChain

/-! ## `git_mirror_content_chain`: the mirror ahead of an upstream -/

def stateTable : List (MirrorState × String) :=
  [(.unknownCommit, "unknown_commit"), (.readable, "readable"), (.unreadable, "unreadable")]

def truthTable : List (Truth × String) := [(.present, "present"), (.absent, "absent")]

def answerTable : List (Answer × String) :=
  [(.answered, "answered"), (.notFound, "not_found"), (.unavailable, "unavailable"),
   (.unknownRevision, "unknown_revision"), (.unsupported, "unsupported")]

def name {α : Type} [BEq α] (table : List (α × String)) (a : α) : String :=
  ((table.find? (·.1 == a)).map (·.2)).getD ""

structure ContentChainInput where
  /-- What the mirror holds for the commit. -/
  mirror : String
  /-- Whether the path really exists at the commit. -/
  truth : String
  /-- Whether the upstream answers at all (it answers truthfully when it does). -/
  upstream_up : Bool
  deriving ToJson, FromJson

structure ContentChainOutput where
  /-- The mirror provider's own answer (`mirror`). -/
  mirror_answer : String
  /-- The chain's answer with the mirror first and the upstream after (`chain`). -/
  chain : String
  deriving ToJson, FromJson

def contentChainAnswer (i : ContentChainInput) : Except String ContentChainOutput := do
  let m ← enumFromJson "mirror state" stateTable (toJson i.mirror)
  let t ← enumFromJson "truth" truthTable (toJson i.truth)
  pure { mirror_answer := name answerTable (mirror m t),
         chain := name answerTable (chain [mirror m t, upstream i.upstream_up t]) }

/-- As `mirror` and `chain [mirror m t, upstream up t]`, over every mirror
state, truth and upstream. -/
def contentChain : Model :=
  Model.ofPartial "git_mirror_content_chain" .fixture contentChainAnswer
    (states.flatMap fun m => truths.flatMap fun t => [true, false].map fun up =>
      ⟨name stateTable m, name truthTable t, up⟩)

/-- The git_mirror models, in fixture order. -/
def models : List Model := [contentChain]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [12]
-- Every answer the fixture prints has a name.
#guard states.all fun m => truths.all fun t => [true, false].all fun up =>
  name answerTable (mirror m t) != "" && name answerTable (chain [mirror m t, upstream up t]) != ""
-- An unreadable mirror tree defers to the upstream.
#guard (contentChain.answer (toJson ({ mirror := "unreadable", truth := "present", upstream_up := true } : ContentChainInput))).toOption ==
  some (toJson ({ mirror_answer := "unavailable", chain := "answered" } : ContentChainOutput))
#guard (contentChain.answer (toJson ({ mirror := "gone", truth := "present", upstream_up := true } : ContentChainInput))).toOption.isNone

end Conformance
end GitMirrorModel
