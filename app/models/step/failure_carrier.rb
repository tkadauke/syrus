# The typed reason a Step failed, kept in `details["failure_problem"]`.
#
# A Step that failed because its Run failed is explained by that Run's
# diagnostic. A Step that failed without a Run (an ownership mismatch, a
# workspace repair, a publication failure whose retry was cancelled) has no
# diagnostic, so whoever fails it declares the Problem here. The `fail` event
# backstops a Run-less Step whose site did not declare one, marked `inferred`.
module Step::FailureCarrier
  extend ActiveSupport::Concern

  FAILURE_PROBLEM_DETAIL_KEY = "failure_problem".freeze

  def failure_problem
    entry = inline_details[FAILURE_PROBLEM_DETAIL_KEY]
    return nil unless entry.is_a?(Hash)

    Problem.resolve(entry["code"], evidence: entry["evidence"].to_h.symbolize_keys,
                                   provenance: entry["provenance"] || :inferred)
  end

  # Does not save: assign before the `fail` transition so it commits with it.
  def declare_failure_problem(problem)
    self.details = details.to_h.merge(FAILURE_PROBLEM_DETAIL_KEY => failure_problem_entry(problem))
    problem
  end

  # What `update_details_columns!` sites write for a Step they fail in bulk.
  def failure_problem_entry(problem)
    { "code" => problem.code, "evidence" => problem.evidence.to_h, "provenance" => problem.provenance }
  end

  # The Problem of this Step's latest failed Run (nil Run: `inferred`).
  def declare_failure_problem_from_runs(evidence: {})
    declare_failure_problem(Problem.from_run(runs.where(state: "failed").reorder(id: :desc).first, evidence: evidence))
  end

  # `fail` event backstop: a Step with a failed Run is explained by it.
  def ensure_failure_problem
    return if inline_details[FAILURE_PROBLEM_DETAIL_KEY].present?
    return if runs.where(state: "failed").exists?

    declare_failure_problem(Problem.from_run(nil, evidence: { undeclared_fail_site: true }))
  end
end
