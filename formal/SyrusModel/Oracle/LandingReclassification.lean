import SyrusModel.LandingReclassification
import SyrusModel.Oracle.Protocol

/-!
# Landing reclassification oracle

Exports the complete small decision made by the locked landing repair: the
stored code rewrite, shared owner pause, and deferred Job withdrawal.
-/

namespace SyrusModel
namespace Oracle

open Lean LandingReclassification

def landingCodeTable : List (Code × String) :=
  [(.pausing, "pausing"), (.deferring, "deferring"), (.other, "other")]
instance : ToJson Code := ⟨enumToJson landingCodeTable⟩
instance : FromJson Code := ⟨enumFromJson "landing code" landingCodeTable⟩

def landingJobStateTable : List (JobState × String) :=
  [(.approved, "approved"), (.implemented, "implemented"), (.landing, "landing")]
instance : ToJson JobState := ⟨enumToJson landingJobStateTable⟩
instance : FromJson JobState := ⟨enumFromJson "Job landing state" landingJobStateTable⟩

structure LandingReclassificationInput where
  stored_code : Option Code
  new_code : Code
  job_state : JobState
  paused : Bool
  other_pausing : Bool
  old_defers : Bool
  new_defers : Bool
  deriving ToJson, FromJson

structure LandingReclassificationOutput where
  rewritten_code : Option Code
  next_paused : Bool
  next_job_state : JobState
  deferral_withdrawn : Bool
  deriving ToJson, FromJson, BEq

def landingReclassificationAnswer (i : LandingReclassificationInput) : LandingReclassificationOutput :=
  let before : State :=
    { code := i.stored_code, landing := i.job_state == .landing, paused := i.paused,
      otherPausing := i.other_pausing }
  let after := reclassify before i.new_code
  let nextState := if after.code == before.code then i.job_state
    else withdrawDeferral i.job_state i.old_defers i.new_defers
  { rewritten_code := after.code
    next_paused := after.paused
    next_job_state := nextState
    deferral_withdrawn := i.job_state == .approved && nextState == .implemented }

/-- The three production code classes are represented by these coherent
combinations: infrastructure pauses and defers, transient only defers, and an
attributable failure does neither. `none` has no old deferral property. -/
def landingStoredCodes : List (Option Code × Bool) :=
  [(none, false), (some .pausing, true), (some .deferring, true), (some .other, false)]

def landingNewCodes : List (Code × Bool) :=
  [(.pausing, true), (.deferring, true), (.other, false)]

def landingReclassificationInputs : List LandingReclassificationInput :=
  landingStoredCodes.flatMap fun (stored, oldDefers) =>
    landingNewCodes.flatMap fun (new, newDefers) =>
      [.approved, .implemented, .landing].flatMap fun state =>
        [false, true].flatMap fun paused =>
          [false, true].map fun other =>
            ⟨stored, new, state, paused, other, oldDefers, newDefers⟩

def landingReclassification : Model :=
  Model.ofFn "landing_reclassification" .fixture landingReclassificationAnswer landingReclassificationInputs

#guard landingReclassificationInputs.length == 144
#guard (landingReclassification.fixtureCases landingReclassification.fixtureInputs).toOption.isSome

def landingReclassificationModels : List Model := [landingReclassification]

end Oracle
end SyrusModel
