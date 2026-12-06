import AgentMemoryModel.Visibility
import SyrusModel.Oracle.Protocol

/-!
# The agent_memory decisions as oracle models (formal/ORACLE.md)

Served by `agent_memory_oracle` (`AgentMemoryModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/agent_memory/formal/fixtures/<name>.json`, which the specs under
`plugins/agent_memory/spec/formal/` compare with the Ruby.
-/

namespace AgentMemoryModel
namespace Conformance

open Lean SyrusModel.Oracle Visibility

/-! ## `memory_context`: `Store.chat_context_lines` over saved memories

One answer composes both halves of the model: which memories can be saved
(`valid`, the `published_only_for_repository_scope` validation), which of
them user 0 sees in the context (`visible`, `Entry.visible_to`), and how the
visible ones, in rank order, are rendered within the byte budget (`render`). -/

structure MemoryJson where
  /-- 0 is the reading user, 1 another user. -/
  owner : Nat
  /-- The memory's repository (0 or 1), or `null` for the global scope. -/
  repo : Option Nat
  published : Bool
  deleted : Bool
  /-- Its line ("[kind] content") in bytes. -/
  length : Nat
  deriving ToJson, FromJson

structure ContextInput where
  /-- In rank order (`Store::ORDER`). -/
  memories : List MemoryJson
  /-- The repositories in the chat's context. -/
  context : List Nat
  budget : Nat
  deriving ToJson, FromJson

structure ContextOutput where
  /-- Per memory: it can be saved. -/
  valid : List Bool
  /-- Per memory: valid and visible to user 0 in the context. -/
  visible : List Bool
  /-- Per memory: the bytes of its line rendered; `null` when it is not
  visible or was left out. -/
  rendered : List (Option Nat)
  /-- Visible memories left out, which the last line reports. -/
  omitted : Nat
  deriving ToJson, FromJson

def fin2 (what : String) (n : Nat) : Except String (Fin 2) :=
  if h : n < 2 then pure ⟨n, h⟩ else throw s!"{what} {n} out of range"

def decodeMemory (j : MemoryJson) : Except String M := do
  let owner ← fin2 "owner" j.owner
  let repo ← match j.repo with
    | none => pure none
    | some r => some <$> fin2 "repository" r
  pure ⟨owner, repo, j.published, j.deleted⟩

/-- Spread the rendering of the visible memories back over every memory. -/
def spread : List Bool → List (Option Nat) → List (Option Nat)
  | [], _ => []
  | false :: vs, rs => none :: spread vs rs
  | true :: vs, r :: rs => r :: spread vs rs
  | true :: vs, [] => none :: spread vs []

def contextAnswer (i : ContextInput) : Except String ContextOutput := do
  let ms ← i.memories.mapM decodeMemory
  let context ← i.context.mapM (fin2 "repository")
  let shown := (ms.zip i.memories).map fun (m, _) => valid m && visible context m
  let lengths := ((ms.zip i.memories).filter fun (m, _) => valid m && visible context m).map (·.2.length)
  let r := render i.budget lengths
  pure { valid := ms.map valid, visible := shown, rendered := spread shown r,
         omitted := (r.filter Option.isNone).length }

def memJson (m : M) (length : Nat) : MemoryJson :=
  ⟨m.owner.val, m.repo.map (·.val), m.published, m.deleted, length⟩

/-- Every memory the model's fields express, valid or not (`mems` keeps only
the valid ones). -/
def allMems : List M :=
  owners.flatMap fun o => repoOpts.flatMap fun r => bools.flatMap fun p => bools.map fun d => ⟨o, r, p, d⟩

/-- Line lengths the Ruby can build: a `[decision] ` label is 11 bytes, so 12
is one byte of content. -/
def lineLengths : List Nat := [12, 20]

def lengthLists : List (List Nat) :=
  [[]] ++ lineLengths.map ([·]) ++
    (lineLengths.flatMap fun a => lineLengths.map fun b => [a, b]) ++
    (lineLengths.flatMap fun a => lineLengths.flatMap fun b => lineLengths.map fun c => [a, b, c])

/-- Budgets at and around every boundary those lines reach. -/
def budgets : List Nat := [0, 1, 11, 12, 13, 19, 20, 21, 24, 31, 32, 33, 40, 41, 52, 53, 60, 61]

/-- The user's own active global memory, the one every user always sees. -/
def ownGlobal : M := ⟨0, none, false, false⟩

/-- Visibility: each memory alone in each context, with room to spare.
Budget: every list of up to three of the user's own global memories against
every budget. -/
def contextCases : List ContextInput :=
  (contexts.flatMap fun c => allMems.map fun m => ⟨[memJson m 40], c.map (·.val), 1000⟩) ++
  (lengthLists.flatMap fun ls => budgets.map fun b => ⟨ls.map (memJson ownGlobal), [], b⟩)

def memoryContext : Model :=
  Model.ofPartial "memory_context" .fixture contextAnswer contextCases

/-- The agent_memory models, in fixture order. -/
def models : List Model := [memoryContext]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard memoryContext.fixtureInputs.length == 96 + 15 * 18
-- The visible memories are the ones `no_private_leak` and
-- `repository_in_context` are about.
#guard contexts.all fun c => allMems.all fun m =>
  !(valid m && visible c m) || (mems.contains m && !m.deleted && (m.owner == 0 || m.published) && repoOk c m)
-- Every answer keeps the budget and accounts for every visible memory
-- (`text_within_budget`, `nothing_silently_dropped`).
#guard contextCases.all fun i =>
  match contextAnswer i with
  | .ok o => (o.rendered.filterMap id).sum ≤ i.budget &&
      (o.rendered.filterMap id).length + o.omitted == (o.visible.filter id).length
  | .error _ => false
#guard (memoryContext.answer (toJson ({ memories := [⟨2, none, false, false, 12⟩], context := [], budget := 0 } : ContextInput))).toOption.isNone

end Conformance
end AgentMemoryModel
