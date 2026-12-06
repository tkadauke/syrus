import SyrusModel.VisualReviewEvidence
import SyrusModel.GithubFileAnswer
import SyrusModel.Oracle.Protocol

/-!
# Visual-review evidence and GitHub file answers as oracle models

Two small decisions (formal/ORACLE.md, the `fixture` backfill): whether a
submitted visual review carries a blocked-evidence warning, and what
`GithubClient#file_bytes_at` answers for one read. As in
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

/-! ## `github_file_answer`: `GithubClient#file_bytes_at` -/

def githubRepoTable : List (GithubFileAnswer.Repo × String) :=
  [(.reachable, "reachable"), (.unreachable, "unreachable"), (.unknownCommit, "unknown_commit")]
instance backfillDToJsonGithubFileAnswerRepo : ToJson GithubFileAnswer.Repo := ⟨enumToJson githubRepoTable⟩
instance backfillDFromJsonGithubFileAnswerRepo : FromJson GithubFileAnswer.Repo := ⟨enumFromJson "repository" githubRepoTable⟩

def githubTruthTable : List (GithubFileAnswer.Truth × String) :=
  [(.present, "present"), (.absent, "absent")]
instance backfillDToJsonGithubFileAnswerTruth : ToJson GithubFileAnswer.Truth := ⟨enumToJson githubTruthTable⟩
instance backfillDFromJsonGithubFileAnswerTruth : FromJson GithubFileAnswer.Truth := ⟨enumFromJson "file" githubTruthTable⟩

/-- `blob`: the bytes; `not_found`: `nil`, a final "no such file";
`fall_through`: `Octokit::NotFound` raised, which the provider turns into an
unknown revision. -/
def githubAnswerTable : List (GithubFileAnswer.Answer × String) :=
  [(.blob, "blob"), (.notFound, "not_found"), (.fallThrough, "fall_through")]
instance backfillDToJsonGithubFileAnswerAnswer : ToJson GithubFileAnswer.Answer := ⟨enumToJson githubAnswerTable⟩
instance backfillDFromJsonGithubFileAnswerAnswer : FromJson GithubFileAnswer.Answer := ⟨enumFromJson "answer" githubAnswerTable⟩

structure GithubFileAnswerInput where
  /-- What GitHub can see of the repository and the ref. -/
  repository : GithubFileAnswer.Repo
  /-- Whether the commit really has the file. -/
  file : GithubFileAnswer.Truth
  deriving ToJson, FromJson

structure GithubFileAnswerOutput where
  answer : GithubFileAnswer.Answer
  deriving ToJson, FromJson

/-- As `GithubFileAnswer.answer`, over every repository state and file. -/
def githubFileAnswer : Model :=
  Model.ofFn "github_file_answer" .fixture
    (fun (i : GithubFileAnswerInput) => ({ answer := GithubFileAnswer.answer i.repository i.file } : GithubFileAnswerOutput))
    (GithubFileAnswer.repos.flatMap fun r => GithubFileAnswer.truths.map fun t => ⟨r, t⟩)

/-- This module's models, in fixture order. -/
def backfillDModels : List Model := [visualReviewEvidence, githubFileAnswer]

#guard backfillDModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard backfillDModels.map (·.fixtureInputs.length) == [60, 6]
-- An approval with no screenshot is flagged; a needs-work one is not.
#guard (visualReviewEvidence.answer (toJson ({ verdict := .approved, screenshots := 0, walls := 0, environment_blocked := false } : VisualReviewEvidenceInput))).toOption ==
  some (toJson ({ flagged := true } : VisualReviewEvidenceOutput))
#guard (visualReviewEvidence.answer (toJson ({ verdict := .needsWork, screenshots := 0, walls := 0, environment_blocked := false } : VisualReviewEvidenceInput))).toOption ==
  some (toJson ({ flagged := false } : VisualReviewEvidenceOutput))
-- An unreachable repository's 404 is not a missing file.
#guard (githubFileAnswer.answer (toJson ({ repository := .unreachable, file := .absent } : GithubFileAnswerInput))).toOption ==
  some (toJson ({ answer := .fallThrough } : GithubFileAnswerOutput))

end Oracle
end SyrusModel
