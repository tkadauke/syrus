import SdlcPipelineModel.StagePlacement

/-!
# The history view places a Job as the live view would have (F230)

`SdlcPipeline::History#stage_at` replays a Job's state at a past instant from
its recorded transitions and places it in a column. It had two divergences
from the live `Stage.for` (`StagePlacement`):

* a deployment status reached at some time put the Job in that deployment
  column for good, so a reopened Job stayed "deployed" while back in triage
  (`before_reopened_stays_deployed`). A first fix ignored evidence only when
  the latest transition was a reopen after it; a reopened Job keeps its
  landed commit and the stage poller can still record a later stage for it,
  and any active move after the reopen also lost the guard
  (`before_stage_after_reopen`); and
* its lifecycle columns left out `needs_triage` and `blocked_by_epic`, so
  those Jobs vanished from history (`before_missing_states`).

Now landing and deployment evidence is ignored while the Job's latest
recorded reopen or close is a reopen (`reopened_at?`), and the lifecycle
columns match the live view.

Proved: the history lifecycle column of every state is the live one
(`history_lifecycle_matches_live`); and for every order of up to three events
among two deployment stages, a reopen, an active move and a re-close, a
reopened Job is never in a deployment column (`reopen_leaves_deployment`) and
a Job closed again is back in the latest stage it reached
(`reclose_restores_deployment`).
-/

namespace SdlcPipelineModel
namespace HistoryPlacement

open StagePlacement

/-- `History#lifecycle_key`. -/
def historyKey (fix : Bool) : St → Option Col
  | .needsTriage => if fix then some .triaging else none
  | .triaging => some .triaging
  | .blockedByEpic => if fix then some .ready else none
  | .backlog | .queued => some .ready
  | .running | .coding | .failed => some .implementing
  | .implemented => some .review
  | .approved | .landing => some .landing
  | _ => none

theorem history_lifecycle_matches_live :
    states.all (fun s => historyKey true s == lifecycle ⟨s, false, false, (false, false)⟩) = true := by
  decide

theorem before_missing_states :
    historyKey false .needsTriage = none ∧ historyKey false .blockedByEpic = none := by decide

/-- Events on a timeline: a deployment stage (0 or 1) is reached, the Job is
reopened (a transition from finished to active), moves between active states,
or is closed again (a transition to finished). -/
inductive Ev where
  | deployed (i : Nat)
  | reopened
  | moved
  | reclosed
  deriving DecidableEq, Repr

def isDeploy : Ev → Bool | .deployed _ => true | _ => false

/-- `History#reopened_at?`: the latest reopen or close is a reopen. -/
def reopenedAt (es : List Ev) : Bool :=
  match (es.filter fun e => e == .reopened || e == .reclosed).getLast? with
  | some .reopened => true
  | _ => false

/-- The latest-reached deployment stage. -/
def latestDeploy (es : List Ev) : Option Nat :=
  (es.filterMap fun | .deployed i => some i | _ => none).getLast?

/-- `stage_at` after the events: originally always the latest deployment
status; F230 skipped it when the latest transition was a reopen after the
latest status; now it is skipped while the Job is reopened. `none` stands
for "placed by the active state". -/
inductive Rule where | original | f230 | now deriving DecidableEq, Repr

def placeAfter (rule : Rule) (es : List Ev) : Option Nat :=
  if rule == .now then (if reopenedAt es then none else latestDeploy es)
  else if rule == .original then latestDeploy es
  else
    let idx := es.zipIdx
    let lastT := (idx.filter fun (e, _) => !isDeploy e).getLast?
    let lastD := (idx.filter fun (e, _) => isDeploy e).getLast?
    match lastD with
    | none => none
    | some (.deployed i, d) => match lastT with
      | some (.reopened, t) => if t > d then none else some i
      | _ => some i
    | some _ => none

def evs : List Ev := [.deployed 0, .deployed 1, .reopened, .moved, .reclosed]
def orders : List (List Ev) :=
  [[]] ++ evs.map (fun a => [a]) ++ (evs.flatMap fun a => evs.map fun b => [a, b]) ++
    (evs.flatMap fun a => evs.flatMap fun b => evs.map fun c => [a, b, c])

/-- A reopened Job (its latest reopen or close is a reopen) is never placed in
a deployment column, whatever was reached before or after; otherwise it is in
the latest stage it reached. -/
theorem reopen_leaves_deployment :
    orders.all (fun es => placeAfter .now es == (if reopenedAt es then none else latestDeploy es)
      && (!reopenedAt es || placeAfter .now es == none)) = true := by native_decide

/-- Closing again brings back the latest stage reached. -/
theorem reclose_restores_deployment :
    orders.all (fun es => !(es.getLast? == some .reclosed) || placeAfter .now es == latestDeploy es) = true := by
  native_decide

/-- Before F230: a reopen kept the deployment column. -/
theorem before_reopened_stays_deployed :
    placeAfter .original [.deployed 0, .reopened] = some 0 := by native_decide

/-- After F230, before this fix: a stage reached after the reopen, or an
active move after it, put the active Job back in a deployment column. -/
theorem before_stage_after_reopen :
    placeAfter .f230 [.reopened, .deployed 1] = some 1 ∧
    placeAfter .f230 [.deployed 0, .reopened, .moved] = some 0 := by native_decide

end HistoryPlacement
end SdlcPipelineModel
