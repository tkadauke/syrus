import SdlcPipelineModel.StagePlacement

/-!
# The history view places a Job as the live view would have (F230)

`SdlcPipeline::History#stage_at` replays a Job's state at a past instant from
its recorded transitions and places it in a column. It had two divergences
from the live `Stage.for` (`StagePlacement`):

* a deployment status reached at some time put the Job in that deployment
  column for good, so a reopened Job stayed "deployed" while back in triage
  (`before_reopened_stays_deployed`); and
* its lifecycle columns left out `needs_triage` and `blocked_by_epic`, so
  those Jobs vanished from history (`before_missing_states`).

Now landing and deployment evidence is ignored once a later recorded
transition (`reopened_since?`) moved the Job to an active state, and the
lifecycle columns match the live view.

Proved: the history lifecycle column of every state is the live one
(`history_lifecycle_matches_live`); and for every order of a deployment, a
reopen and a re-close, a Job whose latest recorded transition is a reopen
after the deployment is placed by its active state, while a Job closed again
is back in the deployment column (`reopen_leaves_deployment`).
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

/-- Events on a timeline: the deployment status is reached, the Job is
reopened (a transition to triaging), or closed again (a transition to
closed). -/
inductive Ev where | deployed | reopened | reclosed deriving DecidableEq, Repr

/-- `stage_at` after the events, in order: the preceding transition is the
last reopen/re-close; deployment evidence counts unless that transition is a
reopen after the deployment. -/
def placeAfter (fix : Bool) (es : List Ev) : Option Col :=
  let deployedAt := es.findIdx? (· == .deployed)
  let lastT := (es.zipIdx.filter fun (e, _) => e != .deployed).getLast?
  match deployedAt with
  | none => match lastT with
    | some (.reopened, _) => some .triaging
    | _ => none
  | some d =>
    match lastT with
    | some (.reopened, i) => if fix && i > d then some .triaging else some (.deploy 0)
    | _ => some (.deploy 0)

def evs : List Ev := [.deployed, .reopened, .reclosed]
def orders : List (List Ev) :=
  [[]] ++ evs.map (fun a => [a]) ++ (evs.flatMap fun a => evs.map fun b => [a, b]) ++
    (evs.flatMap fun a => evs.flatMap fun b => evs.map fun c => [a, b, c])

theorem reopen_leaves_deployment :
    orders.all (fun es =>
      match es.getLast? with
      | some .reopened => !es.contains .deployed || placeAfter true es == some .triaging
      | some .reclosed => !es.contains .deployed || placeAfter true es == some (.deploy 0)
      | _ => true) = true := by native_decide

theorem before_reopened_stays_deployed :
    placeAfter false [.deployed, .reopened] = some (.deploy 0) := by native_decide

end HistoryPlacement
end SdlcPipelineModel
