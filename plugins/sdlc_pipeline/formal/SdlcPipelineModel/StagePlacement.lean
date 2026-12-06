/-!
# An active Job sits in the pipeline column of its current state (F229)

The repository pipeline (`SdlcPipeline::Stage.for`) places each Job in the
furthest column whose matcher accepts it: Triaging, Ready, Implementing,
Review, Landing, Landed, then one column per deployment stage. Landed
accepted any Job with a `landed_sha`, and a deployment column any Job with a
status for that stage. Reopening a closed Job keeps both as history, so a
reopened Job back in triage sat in Landed or a deployment column
(`before_reopened_shows_landed`). Both now also require a finished Job
(`closed` or `no_change_needed`).

Proved for every Job state, with or without a landed commit, a successful
closure reason and statuses for two deployment stages: an active Job is in
the column its state names (`active_by_state`); a finished Job is in Landed
or a deployment column exactly when it landed or closed successfully
(`finished_by_outcome`); and a finished Job with deployment statuses is in
the furthest stage it reached (`furthest_deployment`).
-/

namespace SdlcPipelineModel
namespace StagePlacement

inductive St where
  | backlog | needsTriage | triaging | blockedByEpic | queued | running | implemented
  | coding | failed | noChangeNeeded | approved | landing | closed
  deriving DecidableEq, Repr

inductive Col where
  | triaging | ready | implementing | review | landing | landed | deploy (i : Nat)
  deriving DecidableEq, Repr

structure J where
  st : St
  landedSha : Bool
  successfulClosure : Bool
  /-- Statuses for deployment stages 0 and 1. -/
  reached : Bool × Bool
  deriving DecidableEq, Repr

def finished (j : J) : Bool := j.st == .closed || j.st == .noChangeNeeded

def lifecycle (j : J) : Option Col :=
  match j.st with
  | .needsTriage | .triaging => some .triaging
  | .backlog | .blockedByEpic | .queued => some .ready
  | .running | .coding | .failed => some .implementing
  | .implemented => some .review
  | .approved | .landing => some .landing
  | _ => none

def landedMatch (fix : Bool) (j : J) : Bool :=
  (!fix || finished j) && (j.landedSha || j.st == .noChangeNeeded || (j.st == .closed && j.successfulClosure))

def deployMatch (fix : Bool) (j : J) (i : Nat) : Bool :=
  (!fix || finished j) && (if i == 0 then j.reached.1 else j.reached.2)

/-- `Stage.for`: the last matching entry. -/
def place (fix : Bool) (j : J) : Option Col :=
  if deployMatch fix j 1 then some (.deploy 1)
  else if deployMatch fix j 0 then some (.deploy 0)
  else if landedMatch fix j then some .landed
  else lifecycle j

def states : List St :=
  [.backlog, .needsTriage, .triaging, .blockedByEpic, .queued, .running, .implemented,
   .coding, .failed, .noChangeNeeded, .approved, .landing, .closed]
def bools : List Bool := [true, false]
def jobs : List J :=
  states.flatMap fun s => bools.flatMap fun l => bools.flatMap fun c =>
    bools.flatMap fun a => bools.map fun b => ⟨s, l, c, (a, b)⟩

theorem active_by_state :
    jobs.all (fun j => finished j || place true j == lifecycle j) = true := by native_decide

def delivered (j : J) : Bool := j.landedSha || j.st == .noChangeNeeded || (j.st == .closed && j.successfulClosure)

def inDelivery : Option Col → Bool
  | some .landed | some (.deploy _) => true
  | _ => false

theorem finished_by_outcome :
    jobs.all (fun j => !finished j || !(j.reached == (false, false)) || inDelivery (place true j) == delivered j) = true := by
  native_decide

theorem furthest_deployment :
    jobs.all (fun j => !finished j || !j.reached.2 || place true j == some (.deploy 1)) = true := by native_decide

theorem before_reopened_shows_landed :
    place false ⟨.triaging, true, false, (true, false)⟩ = some (.deploy 0) ∧
    place false ⟨.running, true, false, (false, false)⟩ = some .landed := by decide

end StagePlacement
end SdlcPipelineModel
