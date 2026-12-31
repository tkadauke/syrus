# The structured carrier for why a Workflow failed: a Problem code, its evidence
# and its provenance, written by whoever fails the Workflow.
#
# Every `fail!` site declares what it knows (`declare_problem`), and the `fail`
# event itself backstops a site that did not, so a failed Workflow never has an
# empty carrier. A backstop is `inferred`: it says the Workflow failed and
# which Run's Problem is the best available evidence, not that anyone
# classified the failure where it happened.
#
# Rows written before these columns existed are not backfilled; their carrier
# is nil.
module Workflow::FailureCarrier
  extend ActiveSupport::Concern

  included do
    validates :problem_provenance, inclusion: { in: Problem::PROVENANCES }, allow_nil: true
  end

  # The carried Problem, or nil when none was recorded (or its code is no
  # longer a known Problem::Kind).
  def problem
    return nil if problem_code.blank?

    Problem.resolve(problem_code, evidence: problem_evidence.to_h.symbolize_keys,
                                  provenance: problem_provenance || :inferred)
  end

  # Records `problem` as the failure carrier. Does not save: callers declare it
  # on the Workflow they are about to fail, so it commits with the transition.
  def declare_problem(problem)
    self.problem_code = problem.code
    self.problem_evidence = problem.evidence.to_h
    self.problem_provenance = problem.provenance
    problem
  end

  # Declares the Problem a named reason stands for (the reason is a code a
  # dispatcher already chose, looked up exactly, never read as text). A reason
  # that is not a Problem::Kind falls back to the last failed Run's Problem.
  def declare_problem_for_reason(reason, evidence: {})
    problem = Problem.resolve(reason, evidence: evidence) if reason.present?
    declare_problem(problem || problem_from_last_failed_run(evidence: evidence.merge(reason: reason.to_s.presence).compact))
  end

  # The Problem of the most recent failed Run of this Workflow, or an
  # `application_error` marked `inferred` when no Run explains it.
  def declare_problem_from_last_failed_run(evidence: {})
    declare_problem(problem_from_last_failed_run(evidence: evidence))
  end

  def problem_from_last_failed_run(evidence: {})
    last_failed = Run.where(step_id: steps.select(:id), state: "failed").reorder(id: :desc).first
    Problem.from_run(last_failed, evidence: evidence)
  end

  # `fail` event backstop (see the `before:` on the event).
  def ensure_failure_problem
    declare_problem_from_last_failed_run(evidence: { undeclared_fail_site: true }) if problem_code.blank?
  end

  # A failure the declared Problem says is the repository's own configuration
  # (the base branch is gone) opens a repository issue, which holds the
  # main-grader schedule until its probe passes. Reads the carried code only.
  def open_repository_config_issue
    return unless problem_code == RepositoryConfigIssue::Kind::BaseBranchMissing.kind_name

    RepositoryConfigIssue.open_from_problem!(job&.repository, problem)
  end
end
