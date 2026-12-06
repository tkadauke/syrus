/-!
# A whiteboard save never silently overwrites another edit (F237)

Two writers edit a chat's whiteboard. The agent's draw tools go through
`Whiteboard::Canvas.mutate`, which locks the board row, reads the scene,
adds its element and bumps the version. The UI saves its whole scene with
the version it last saw (`ChatWhiteboardsController#update`): equal, it
replaces the scene and bumps the version; otherwise it answers 409 with the
current scene. The UI save locked the *chat session* row and read the board
without a lock, so the two did not exclude each other: a save that read
version v before an agent edit committed v+1 still matched and replaced
the scene, losing the agent's element (`before_lost_edit`). The save now
locks and re-reads the board row too.

Proved over every interleaving of an agent edit and a UI save (the save's
read, compare-and-write as separate steps): every committed edit survives
or is rejected visibly (the save answers 409) (`no_silent_loss`), and the
version counts the committed writes (`version_counts_writes`). The
`no_lost_edit` oracle model (`Conformance`) serves `run true` to the Ruby,
which replays each interleaving against the real controller and `mutate`.
-/

namespace WhiteboardModel
namespace NoLostEdit

structure S where
  version : Nat
  /-- The agent's element is in the stored scene. -/
  agentShape : Bool
  /-- The UI's scene is stored. -/
  uiScene : Bool
  /-- The version the save read (`none` before the read). -/
  readVersion : Option Nat
  conflict : Bool
  writes : Nat
  deriving DecidableEq, Repr

inductive Ev where | agent | uiRead | uiWrite deriving DecidableEq, Repr

/-- `locked`: the save's read and write happen under the board lock, so
`uiRead` sees any committed agent edit and nothing commits between it and
`uiWrite` (the model keeps them adjacent by re-reading at write time). -/
def step (locked : Bool) (expected : Nat) (s : S) : Ev → S
  | .agent => { s with version := s.version + 1, agentShape := true, writes := s.writes + 1 }
  | .uiRead => { s with readVersion := some s.version }
  | .uiWrite =>
    let seen := if locked then s.version else s.readVersion.getD s.version
    if seen == expected then
      -- the UI's scene replaces the stored one (it was built before the agent edit)
      { s with version := s.version + 1, uiScene := true, agentShape := false, writes := s.writes + 1 }
    else { s with conflict := true }

def run (locked : Bool) (expected : Nat) (s : S) : List Ev → S
  | [] => s
  | e :: es => run locked expected (step locked expected s e) es

def orders : List (List Ev) :=
  [[.agent, .uiRead, .uiWrite], [.uiRead, .agent, .uiWrite], [.uiRead, .uiWrite, .agent]]

def init : S := ⟨0, false, false, none, false, 0⟩

/-- The agent edited before the save wrote, so the save's scene lacks it:
the save must not replace the scene silently. -/
def agentBeforeWrite : List Ev → Bool
  | [.uiRead, .uiWrite, .agent] => false
  | _ => true

theorem no_silent_loss :
    orders.all (fun es => let r := run true 0 init es;
      !agentBeforeWrite es || r.agentShape || r.conflict) = true := by decide

theorem version_counts_writes :
    orders.all (fun es => let r := run true 0 init es; r.version == r.writes) = true := by decide

theorem before_lost_edit :
    let r := run false 0 init [.uiRead, .agent, .uiWrite]
    r.agentShape = false ∧ r.conflict = false := by decide

end NoLostEdit
end WhiteboardModel
