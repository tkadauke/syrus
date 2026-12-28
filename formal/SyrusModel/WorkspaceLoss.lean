/-!
# Storage loss leaves no Run pinned to the lost workspace (F207)

A worker or its storage disappears, and a Workflow's mutable workspace with
it. `WorkflowWorkspaceRecovery` then has three outcomes:

* **Resume** (the workspace was reconstructed from a durable head): stranded
  grader Runs and the other replayable Runs are requeued to the rebuilt
  workspace (`requeue!(run, to_reconstructed_workspace: true)`).
* **Release** (no reconstruction, but no live Run uses the workspace):
  the affinity is cleared and every stranded Run is requeued anywhere
  (`release_unused_workspace!`).
* **RetryRequired** (a running Run is not replay-safe, or nothing can be
  rebuilt while a Run needs the workspace): the repair fails the attempt
  (`RepairExecutor#fail_for_retry!`), failing every active Run.

A Run whose heartbeat is still fresh (`live_execution?`) has a live process
and is left alone by every outcome: it is not executing from the lost storage.

This file proves, over every active Run in every class:

1. `before_strands`: before F207, Resume requeued only the *last* non-grader
   Run, so a second queued non-grader Run (a review panel member) stayed
   pinned to the lost storage.
2. `after_no_pinned`: after F207, under every outcome, every active Run that
   is not live ends up off the lost storage (requeued to the rebuilt workspace,
   requeued anywhere, or failed).
-/

namespace SyrusModel
namespace WorkspaceLoss

/-- How recovery classifies an active Run. -/
inductive RunClass
  | live              -- running with a fresh heartbeat: left alone
  | graderStranded    -- a stranded grader / preflight grader
  | controlQueued     -- a queued non-grader Run (never started)
  | controlReplaySafe -- a running non-grader Run that is replay-safe (grader_collect, workspace-free)
  | controlUnsafe     -- a running Run that may mutate the workspace
  deriving DecidableEq, Repr

/-- Where an active Run ends up after recovery. -/
inductive Placement
  | untouchedLive   -- still executing on its own (live) process
  | rebuilt         -- requeued to the reconstructed workspace
  | anywhere        -- requeued without affinity
  | failed          -- the attempt failed; the Run is terminal
  | lostStorage     -- still pinned to the lost workspace (the bad outcome)
  deriving DecidableEq, Repr

inductive Outcome | resume | release | retryRequired
  deriving DecidableEq, Repr

/-- Resume picks its outcome only when no unsafe Run is running (`Resume#call`);
Release only when no live Run uses the workspace; otherwise RetryRequired. -/
def outcomeFor (runs : List RunClass) (reconstructed : Bool) (workspaceFree : Bool) : Outcome :=
  if runs.contains .controlUnsafe then .retryRequired
  else if reconstructed then .resume
  else if workspaceFree then .release
  else .retryRequired

/-- Where Run `i` of `runs` lands. `lastOnly` is the pre-F207 Resume, which
requeued only the last non-grader Run. -/
def place (lastOnly : Bool) (outcome : Outcome) (runs : List RunClass) (i : Nat) (c : RunClass) : Placement :=
  match outcome, c with
  | _, .live => .untouchedLive
  | .retryRequired, _ => .failed
  | .release, _ => .anywhere
  | .resume, .graderStranded => .rebuilt
  | .resume, _ =>
    let controlIdx := (runs.zipIdx.filter fun (r, _) => r == .controlQueued || r == .controlReplaySafe).map (·.2)
    if !lastOnly || controlIdx.getLast? == some i then .rebuilt else .lostStorage

def placements (lastOnly : Bool) (runs : List RunClass) (reconstructed workspaceFree : Bool) : List Placement :=
  let o := outcomeFor runs reconstructed workspaceFree
  runs.zipIdx.map fun (c, i) => place lastOnly o runs i c

/-- Two queued panel members and nothing else, workspace rebuilt. -/
def panel : List RunClass := [.controlQueued, .controlQueued]

theorem before_strands : (placements true panel true false).contains .lostStorage = true := by decide

theorem after_panel : (placements false panel true false).contains .lostStorage = false := by decide

/-- After F207 no Run is left on the lost storage, for any Run list,
any reconstruction result and any workspace-free answer. -/
theorem after_no_pinned (runs : List RunClass) (r w : Bool) :
    (placements false runs r w).contains .lostStorage = false := by
  unfold placements
  generalize outcomeFor runs r w = o
  induction runs.zipIdx with
  | nil => rfl
  | cons head tail ih =>
    obtain ⟨c, i⟩ := head
    simp only [List.map_cons, List.contains_cons, ih, Bool.or_false]
    cases o <;> cases c <;> simp [place]

/-- Fresh checkouts and dead holders release the affinity before enqueue. -/
def retryAffinity (source holderLive : Bool) (previous : Option Nat) : Option Nat :=
  if source || !holderLive then none else previous

theorem retry_releases_lost_storage (source : Bool) (previous : Option Nat) :
    retryAffinity source false previous = none := by simp [retryAffinity]

theorem retry_from_source_unpinned (live : Bool) (previous : Option Nat) :
    retryAffinity true live previous = none := by simp [retryAffinity]

end WorkspaceLoss
end SyrusModel
