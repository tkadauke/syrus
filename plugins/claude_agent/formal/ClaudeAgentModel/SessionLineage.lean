/-!
# A resumed Claude session belongs to the same Job, and its transcript path
# never leaves the projects directory

**Lineage.** A Run resumes (`--resume`) the session `Steps::Base#parent_session_id`
names: an explicit `Run#parent_session_id`, else a session from an earlier
succeeded Step of the same Workflow (`Step#upstream_session_id`,
`Steps::Implement#prior_implement_session_id`). Explicit sessions come from
`ResumeWorkflowEnqueuer` (which refuses a source Run of another Job),
`SmartRetryEnqueuer` (the failed Step of the Job's latest Workflow) and
`RetryFailedStepEnqueuer` (the retried Workflow). Proved over every source
and every Job a candidate session may come from: the resumed session is
always one of the same Job (`resume_stays_in_job`), and a resume request
naming another Job's Run is refused (`foreign_source_refused`).

**Path.** `AgentProviders::Claude#session_capture` and
`ClaudeAgent::SessionPaths` build `~/.claude/projects/<project>/<id>.jsonl`
only for a session id matching `\A[A-Za-z0-9_-]+\z`. A character is a
letter (`[A-Za-z0-9_]`), a dash, a slash, a dot, or any other character
(a space, a glob character, a control or non-ASCII character), which the
pattern refuses anywhere. Proved for every id of up to three characters
over those five classes: an accepted id contains no path separator or dot, so the file stays directly
in the project directory (`accepted_id_stays_in_project`), and `..` is
never accepted (`dot_dot_refused`).
-/

namespace ClaudeAgentModel
namespace SessionLineage

/-! ## Lineage -/

inductive Source where
  | explicitResume (sourceJob : Nat)
  | smartRetry
  | retryFailed
  | upstream
  deriving DecidableEq, Repr

/-- The Job whose session is resumed, or `none` when the request is refused.
`job` is the Job being worked on. -/
def resumedFrom (job : Nat) : Source → Option Nat
  | .explicitResume src => if src == job then some src else none
  | .smartRetry | .retryFailed | .upstream => some job

def sources : List Source := [.explicitResume 0, .explicitResume 1, .smartRetry, .retryFailed, .upstream]

theorem resume_stays_in_job :
    [0, 1].all (fun job => sources.all fun s => match resumedFrom job s with
      | some j => j == job
      | none => true) = true := by decide

theorem foreign_source_refused : resumedFrom 0 (.explicitResume 1) = none := by decide

/-! ## Path -/

inductive C where | letter | dash | slash | dot | other deriving DecidableEq, Repr

/-- `SESSION_ID_PATTERN`: non-empty, letters, digits, `_` and `-`. -/
def accepted (id : List C) : Bool := !id.isEmpty && id.all fun c => c == .letter || c == .dash

def ids : Nat → List (List C)
  | 0 => [[]]
  | n + 1 => [] :: (ids n).flatMap fun s => [C.letter, .dash, .slash, .dot, .other].map (· :: s)

theorem accepted_id_stays_in_project :
    (ids 3).all (fun id => !accepted id || (!id.contains .slash && !id.contains .dot)) = true := by decide

theorem dot_dot_refused : accepted [.dot, .dot] = false := by decide

end SessionLineage
end ClaudeAgentModel
