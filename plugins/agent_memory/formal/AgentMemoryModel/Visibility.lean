/-!
# A user sees only their own memories and others' published repository ones;
# the pinned memory context stays within its budget and counts what it left out

`AgentMemory::Entry.visible_to(user, repositories)` is what every agent
prompt and memory tool reads: the user's own active global memories, their
own active memories for the given repositories, and other users' active
memories for those repositories that were published. Publishing is only
allowed for repository-scoped memories (validated).

`Store.chat_context_lines` renders the visible memories into the chat
system prompt, clipping each line's memory text to the bytes left and
skipping the rest once the budget is spent, then reports how many it
skipped. The per-line "  - " and "..." are not counted (the existing spec
caps the memory text).

Proved for every memory over two users, the global and two repository
scopes, published or not, deleted or not, and every context of up to two
repositories: a visible memory is active and either the user's own or a
published one for a repository in the context (`no_private_leak`), and a
repository memory is visible only for a repository in the context
(`repository_in_context`). For every list of up to four memories of up to
three bytes and budgets up to six: the rendered memory text fits the budget
(`text_within_budget`) and every memory is rendered or counted as omitted
(`nothing_silently_dropped`).
-/

namespace AgentMemoryModel
namespace Visibility

structure M where
  owner : Fin 2
  /-- `none` is the global scope. -/
  repo : Option (Fin 2)
  published : Bool
  deleted : Bool
  deriving DecidableEq, Repr

/-- `visible_to(user 0, repos)`. -/
def visible (repos : List (Fin 2)) (m : M) : Bool :=
  !m.deleted &&
    ((m.owner == 0 && m.repo == none) ||
     (m.owner == 0 && (match m.repo with | some r => repos.contains r | none => false)) ||
     (m.owner != 0 && m.published && (match m.repo with | some r => repos.contains r | none => false)))

/-- Valid memories: only repository-scoped ones can be published. -/
def valid (m : M) : Bool := !m.published || m.repo.isSome

def owners : List (Fin 2) := [0, 1]
def repoOpts : List (Option (Fin 2)) := [none, some 0, some 1]
def bools : List Bool := [true, false]
def mems : List M :=
  (owners.flatMap fun o => repoOpts.flatMap fun r => bools.flatMap fun p => bools.map fun d => ⟨o, r, p, d⟩).filter valid
def contexts : List (List (Fin 2)) := [[], [0], [1], [0, 1]]

theorem no_private_leak :
    contexts.all (fun c => mems.all fun m => !visible c m || (!m.deleted && (m.owner == 0 || m.published))) = true := by
  decide

def repoOk (c : List (Fin 2)) (m : M) : Bool :=
  match m.repo with
  | some r => c.contains r
  | none => m.owner == 0

theorem repository_in_context :
    contexts.all (fun c => mems.all fun m =>
      !visible c m || repoOk c m) = true := by
  decide

/-! ## Budget -/

/-- `chat_context_lines`: each memory's byte length in; per memory, the bytes
rendered (`none` when skipped). -/
def render : Nat → List Nat → List (Option Nat)
  | _, [] => []
  | remaining, len :: rest =>
    if remaining = 0 then none :: render remaining rest
    else let clipped := min len remaining
      some clipped :: render (remaining - clipped) rest

def lens : Nat → List (List Nat)
  | 0 => [[]]
  | n + 1 => [] :: (lens n).flatMap fun l => [1, 2, 3].map (· :: l)

theorem text_within_budget :
    (lens 4).all (fun ls => (List.range 7).all fun b =>
      ((render b ls).filterMap id).sum ≤ b) = true := by decide

theorem nothing_silently_dropped :
    (lens 4).all (fun ls => (List.range 7).all fun b =>
      let r := render b ls
      (r.filterMap id).length + (r.filter Option.isNone).length == ls.length) = true := by decide

end Visibility
end AgentMemoryModel
