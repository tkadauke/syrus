import SyrusModel.VisualReviewEvidence
import SyrusModel.Oracle.Protocol

/-!
# Visual-review evidence as an oracle model

A small decision (formal/ORACLE.md, the `fixture` backfill): whether a
submitted visual review carries a blocked-evidence warning. As in
`SyrusModel.Oracle.Gates`, each answer is the model's own definition and each
fixture is every input the model enumerates; field names are the ones the
specs under `spec/formal/` read.
-/

namespace SyrusModel
namespace Oracle

open Lean

/-! ## `visual_review_evidence`: `VisualReviewEvidenceGuard#blocked_evidence_reason` -/

def visualReviewVerdictTable : List (VisualReviewEvidence.Verdict × String) :=
  [(.approved, "approved"), (.needsWork, "needs_work"), (.skipped, "skipped")]
instance backfillDToJsonVisualReviewEvidenceVerdict : ToJson VisualReviewEvidence.Verdict := ⟨enumToJson visualReviewVerdictTable⟩
instance backfillDFromJsonVisualReviewEvidenceVerdict : FromJson VisualReviewEvidence.Verdict := ⟨enumFromJson "verdict" visualReviewVerdictTable⟩

structure VisualReviewEvidenceInput where
  verdict : VisualReviewEvidence.Verdict
  /-- Screenshots this run captured. -/
  screenshots : Nat
  /-- How many of them show an authentication, credentials or error wall. -/
  walls : Nat
  /-- The critique names an environment blocker. -/
  environment_blocked : Bool
  deriving ToJson, FromJson

structure VisualReviewEvidenceOutput where
  /-- The iteration records a `blocked_evidence_reason`. -/
  flagged : Bool
  deriving ToJson, FromJson

/-- As `VisualReviewEvidence.flagged`, over every submission the model
enumerates (`subs`: 0 to 3 screenshots, any number of them walls). -/
def visualReviewEvidence : Model :=
  Model.ofFn "visual_review_evidence" .fixture
    (fun (i : VisualReviewEvidenceInput) =>
      ({ flagged := VisualReviewEvidence.flagged ⟨i.verdict, i.screenshots, i.walls, i.environment_blocked⟩ }
        : VisualReviewEvidenceOutput))
    (VisualReviewEvidence.subs.map fun s => ⟨s.verdict, s.shots, s.walls, s.envBlocked⟩)

/-- This module's models, in fixture order. -/
def backfillDModels : List Model := [visualReviewEvidence]

#guard backfillDModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard backfillDModels.map (·.fixtureInputs.length) == [60]
-- An approval with no screenshot is flagged; a needs-work one is not.
#guard (visualReviewEvidence.answer (toJson ({ verdict := .approved, screenshots := 0, walls := 0, environment_blocked := false } : VisualReviewEvidenceInput))).toOption ==
  some (toJson ({ flagged := true } : VisualReviewEvidenceOutput))
#guard (visualReviewEvidence.answer (toJson ({ verdict := .needsWork, screenshots := 0, walls := 0, environment_blocked := false } : VisualReviewEvidenceInput))).toOption ==
  some (toJson ({ flagged := false } : VisualReviewEvidenceOutput))

end Oracle
end SyrusModel
