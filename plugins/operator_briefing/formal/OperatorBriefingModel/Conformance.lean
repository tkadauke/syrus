import OperatorBriefingModel.ScheduledSupersede
import SyrusModel.Oracle.Protocol

/-!
# The operator_briefing decisions as oracle models (formal/ORACLE.md, step 5)

Served by `operator_briefing_oracle` (`OperatorBriefingModel.Oracle`). Each
model's answer is the model's own definition; `formal/regenerate-fixtures`
writes `plugins/operator_briefing/formal/fixtures/<name>.json`, which the specs
under `plugins/operator_briefing/spec/formal/` compare with the Ruby.
-/

namespace OperatorBriefingModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `scheduled_supersede`: `OperatorBriefing::Scheduler#run!` -/

/-- `ScheduledSupersede.Fail`'s names. -/
def failTable : List (ScheduledSupersede.Fail × String) :=
  [(.none, "none"), (.beforeClose, "before_close"), (.afterClose, "after_close"),
   (.afterCreate, "after_create")]

structure ScheduledSupersedeInput where
  /-- The user starts with a live briefing for the repository. -/
  old_live : Bool
  /-- Where the scheduled generation fails, as a `failTable` name. -/
  fail : String
  deriving ToJson, FromJson

structure ScheduledSupersedeOutput where
  /-- The starting briefing's Job is still open after the tick. -/
  old_kept : Bool
  /-- A replacement briefing with an open Job exists after the tick. -/
  new_live : Bool
  deriving ToJson, FromJson

/-- As `ScheduledSupersede.commit true`: the scheduler runs each generation
in its own savepoint. -/
def scheduledSupersedeAnswer (i : ScheduledSupersedeInput) : Except String ScheduledSupersedeOutput := do
  let f ← enumFromJson "failure point" failTable (toJson i.fail)
  let s := ScheduledSupersede.commit true ⟨i.old_live, false⟩ f
  pure { old_kept := s.oldLive, new_live := s.newLive }

/-- Every starting state of the model against every failure point. -/
def scheduledSupersede : Model :=
  Model.ofPartial "scheduled_supersede" .fixture scheduledSupersedeAnswer
    (ScheduledSupersede.starts.flatMap fun s =>
      ScheduledSupersede.fails.filterMap fun f =>
        (failTable.lookup f).map fun name => ⟨s.oldLive, name⟩)

/-- The operator_briefing models, in fixture order. -/
def models : List Model := [scheduledSupersede]

theorem failTable_covers :
    ScheduledSupersede.fails.all (fun f => (failTable.lookup f).isSome) = true := by decide

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [8]
-- A rescued failure after the close keeps the live briefing.
#guard (scheduledSupersede.answer (toJson ({ old_live := true, fail := "after_close" } : ScheduledSupersedeInput))).toOption ==
  some (toJson ({ old_kept := true, new_live := false } : ScheduledSupersedeOutput))
#guard (scheduledSupersede.answer (toJson ({ old_live := true, fail := "nope" } : ScheduledSupersedeInput))).toOption.isNone

end Conformance
end OperatorBriefingModel
