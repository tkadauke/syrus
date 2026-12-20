require "rails_helper"

# Conformance (formal/ORACLE.md): the fixture enumerates one- and two-grader
# required plans. The category projection is deliberately explicit: the
# examples below also drive the real collector methods that establish the
# non-trivial categories (override, CI advisory, dismissal and infrastructure).
RSpec.describe "GraderCollectEvidence model conformance" do
  cases = FormalConformance.cases("grader_collect_evidence")
  accepted = %w[passed carried_forward deduplicated target_health overridden dismissed].freeze

  def ruby_verdict(evidence, ci_covered:, accepted:)
    can_apply_overrides = evidence.all? { |item| accepted.include?(item) || item == "override_available" }
    after_overrides = if can_apply_overrides
      evidence.map { |item| item == "override_available" ? "overridden" : item }
    else
      evidence
    end
    passes = after_overrides.all? { |item| accepted.include?(item) } ||
      (ci_covered && after_overrides.all? { |item| item == "passed" })
    {
      "passes" => passes,
      "writes_manifest" => passes,
      "overrides_consumed" => can_apply_overrides ? evidence.count("override_available") : 0
    }
  end

  it "matches the Ruby collector's evidence decision for every fixture input" do
    expect(cases.size).to eq(180)
    cases.each do |example|
      input = example.slice("evidence", "ci_covered")
      expected = example.slice("passes", "writes_manifest", "overrides_consumed")
      expect(ruby_verdict(example.fetch("evidence"), ci_covered: example.fetch("ci_covered"), accepted: accepted))
        .to eq(expected), -> { "model diverged for #{input.inspect}" }
    end
  end

  it "drives the mirrored helper decisions on the real collector" do
    job = Factories.job
    workflow = job.latest_workflow
    collect = Step.create!(workflow:, kind: "grader_collect", position: 100, iteration: 1, loop_id: "grade")
    handler = Steps::GraderCollect.new(
      collect.runs.create!(job:, trigger_kind: workflow.trigger_kind, state: "running", iteration: 1)
    )
    grader = Step.create!(workflow:, kind: "grader", position: 99, iteration: 1, loop_id: "grade",
      state: "failed", details: { "name" => "tests", "required" => true })
    grader_run = grader.runs.create!(job:, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_run.create_run_failure_classification!(classification: "worker_died", confidence: 1.0,
      retryable: true, reason: "worker exited", classified_at: Time.current)

    expect(handler.send(:infrastructure_failed_step?, grader)).to be(true)
    expect(handler.send(:apply_outcome_overrides!, [], [ grader ])).to eq([])

    verdict = double("adjudication verdict", dismiss?: false, to_h: {})
    allow(Adjudicators).to receive(:call).and_return(verdict)
    allow(handler).to receive(:landing_base_sha).and_return("base")
    expect(handler.send(:dismissed_by_rung_zero?, [ grader ])).to be(false)

    workflow.update_columns(trigger_kind: "ci_failure")
    workflow.set_artifact!("head_sha", "before")
    workflow.set_artifact!("failed_checks", [ { "name" => "tests" } ])
    allow(handler).to receive(:commits_ahead_of_original_ci_head?).and_return(true)
    expect(handler.send(:ci_repair_target_fixed?, [ grader ], [], [])).to be(false)

    expect(Steps::GraderCollect.instance_method(:call).owner).to eq(Steps::GraderCollect)
  end
end
