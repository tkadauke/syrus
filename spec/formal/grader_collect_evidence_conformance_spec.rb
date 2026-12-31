require "rails_helper"

# Conformance (formal/ORACLE.md): every fixture case drives the production
# collector. Only persistence, logging, and evidence-source boundaries are
# replaced; classification, atomic overrides, and final gate control flow are
# the real Ruby implementation.
RSpec.describe "GraderCollectEvidence model conformance" do
  cases = FormalConformance.cases("grader_collect_evidence")
  Rejected = Class.new(StandardError)

  def grader_for(category, index)
    succeeded = category == "passed"
    double(
      "grader #{index} (#{category})",
      id: index + 1,
      state: succeeded ? "succeeded" : "failed",
      details: {
        "name" => "#{category}-#{index}",
        "target_label" => "//:grade/#{category}-#{index}",
        "required" => category != "deduplicated",
        "category" => category
      },
      succeeded?: succeeded,
      failed?: !succeeded,
      cancelled?: false
    )
  end

  it "matches GraderCollect#call for every fixture input" do
    outcomes = %w[passed carried_forward deduplicated target_health override_available overridden dismissed failed infrastructure_failed]
    expect_input_coverage(cases, flags: %w[ci_covered], evidence: sequences_of(outcomes, 1..2))
    job = Factories.job
    workflow = job.latest_workflow
    collect = Step.create!(workflow:, kind: "grader_collect", position: 100, iteration: 1, loop_id: "grade")

    cases.each do |example|
      run = collect.runs.create!(job:, trigger_kind: workflow.trigger_kind, state: "running", iteration: 1)
      handler = Steps::GraderCollect.new(run)
      evidence = example.fetch("evidence")
      graders = evidence.each_with_index.filter_map do |category, index|
        grader_for(category, index) if %w[passed override_available overridden dismissed failed infrastructure_failed].include?(category)
      end
      carried = evidence.each_index.filter_map do |index|
        { "name" => "carried-#{index}", "required" => true } if evidence[index] == "carried_forward"
      end
      deduplicated = evidence.each_index.filter_map do |index|
        { "name" => "deduplicated-#{index}", "required" => true } if evidence[index] == "deduplicated"
      end
      target_health = evidence.each_index.filter_map do |index|
        { "name" => "target-health-#{index}", "required" => true } if evidence[index] == "target_health"
      end
      consumed = 0
      manifests = 0

      allow(handler).to receive(:current_iteration_graders).and_return(graders)
      allow(handler).to receive(:carried_forward_grader_entries).and_return(carried)
      allow(handler).to receive(:resolved_deduplicated_grader_entries).and_return(deduplicated)
      allow(handler).to receive(:target_health_skipped_entries).and_return(target_health)
      allow(handler).to receive(:escalate_repeated_timeouts!).and_return([])
      allow(handler).to receive(:append_iteration_results!)
      allow(handler).to receive(:archive_grade_logs!)
      allow(handler).to receive(:record_grader_loop_metrics!)
      allow(handler).to receive(:record_grader_conclusions!)
      allow(handler).to receive(:record_infrastructure_evidence!).and_return([])
      allow(handler).to receive(:current_head_sha).and_return("head")
      allow(handler).to receive(:current_tree_sha).and_return("tree")
      allow(handler).to receive(:landing_base_sha).and_return("base")
      allow(handler).to receive(:landing_base_ref).and_return("main")
      allow(handler).to receive(:log)
      allow(handler).to receive(:record_landing_validation!) { manifests += 1 }
      allow(handler).to receive(:record_validation_manifest!) { manifests += 1 }
      allow(handler).to receive(:infrastructure_failure_classification_for) do |grader|
        "worker_died" if grader.details["category"] == "infrastructure_failed"
      end
      allow(handler).to receive(:dismissed_by_rung_zero?) do |failed|
        failed.any? && failed.all? { |grader| grader.details["category"] == "dismissed" }
      end
      allow(handler).to receive(:fail_for_infrastructure!) { raise Rejected }
      allow(handler).to receive(:fail_for_repeated_timeouts!) { raise Rejected }
      allow(handler).to receive(:fail_with!) { raise Rejected }
      allow(GraderConclusionCache).to receive(:aggregate_status_for).and_return("failed")
      allow(WorkflowOutcomeOverrides::GraderResult).to receive(:new) do |grader_step:, **|
        category = grader_step.details["category"]
        applicable = category.in?(%w[override_available overridden])
        candidate = double("override candidate", applicable?: applicable)
        allow(candidate).to receive(:apply!) do
          consumed += 1 if category == "override_available"
          true
        end
        candidate
      end

      passes = begin
        handler.call
        true
      rescue Rejected
        false
      end

      actual = {
        "passes" => passes,
        "writes_manifest" => manifests.positive?,
        "overrides_consumed" => consumed
      }
      expected = example.slice("passes", "writes_manifest", "overrides_consumed")
      expect(actual).to eq(expected), -> { "real collector diverged for #{example.slice('evidence', 'ci_covered').inspect}" }
    end
  end

  it "exercises the real CI-repair, dismissal, and infrastructure helpers" do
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

    verdict = double("adjudication verdict", dismiss?: true, adjudicator: "test", to_h: {})
    allow(Adjudicators).to receive(:call).and_return(verdict)
    allow(handler).to receive(:landing_base_sha).and_return("base")
    allow(handler).to receive(:mark_accepted_failures!)
    expect(handler.send(:dismissed_by_rung_zero?, [ grader ])).to be(true)

    workflow.update_columns(trigger_kind: "ci_failure")
    workflow.set_artifact!("head_sha", "before")
    workflow.set_artifact!("failed_checks", [ { "name" => "tests" } ])
    grader.update!(state: "succeeded", details: grader.details.merge("ci_checks" => [ "tests" ]))
    allow(handler).to receive(:commits_ahead_of_original_ci_head?).and_return(true)
    expect(handler.send(:ci_repair_target_fixed?, [ grader ], [], [])).to be(true)
  end
end
