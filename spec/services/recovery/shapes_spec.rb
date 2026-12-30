require "rails_helper"

RSpec.describe Recovery::Shapes do
  def failed_workflow(reason: nil)
    job = Factories.job_record(state: "failed")
    Workflow.create!(job:, trigger_kind: "initial", state: "failed", failure_reason: reason,
      artifacts: reason ? { "failure_reason" => reason } : {})
  end

  it "declares frozen action and copy for every workflow-level shape" do
    names = described_class::REGISTRY.map(&:name)
    expect(names).to eq(names.uniq)
    expect(names).to include(
      *%w[Blocked NoProgress LandingRepairExhausted LoopExhausted ReviewBudgetExhausted CancelledTail
        StrandedStep PublicationMissing UnclearedBarrier TerminalDescendantFailed NotLatest CleanedUp].map { |name| "Recovery::Shapes::#{name}" }
    )
    described_class::REGISTRY.each do |resolver|
      declarations = resolver == described_class::LandingRepairExhausted ? resolver::VARIANTS.values : [ resolver.shape ]
      expect(declarations).to all(have_attributes(action: be_in(Problem::Kind::REMEDIATIONS), copy: include("headline", "explanation")))
      expect(declarations).to all(be_frozen)
      expect(declarations.map(&:copy)).to all(be_frozen)
    end
  end

  it "maps every explicit StepDispatcher hard-fail reason" do
    source = Rails.root.join("app/services/step_dispatcher.rb").read
    literal_reasons = source.scan(/hard_fail_workflow!\(\s*["']([^"']+)["']\s*\)/).flatten
    constant_reasons = source.scan(/hard_fail_workflow!\(\s*(LOOP_EXHAUSTED_AFTER_GRADER_FAILURE|GraderLoopProgress::NO_PROGRESS_REASON)\s*\)/).flatten.map do |name|
      name == "LOOP_EXHAUSTED_AFTER_GRADER_FAILURE" ? StepDispatcher::LOOP_EXHAUSTED_AFTER_GRADER_FAILURE : GraderLoopProgress::NO_PROGRESS_REASON
    end
    derived_reasons = source.scan(/["'](landing_repair_[a-z_]+_exhausted)["']/).flatten

    expect((literal_reasons + constant_reasons + derived_reasons).uniq)
      .to all(satisfy { |reason| described_class.for_reason(reason).present? })
  end

  it "maps every RunJob workflow block path" do
    source = Rails.root.join("app/jobs/run_job.rb").read
    block_methods = source.scan(/^  def (\w+!?)(.*?)(?=^  def |\z)/m)
      .filter_map { |(name), body| name if body.include?("@workflow.block!") }

    expect(block_methods).to contain_exactly("block_after_cannot_proceed!")
    expect(described_class::Blocked.shape).to have_attributes(action: :resume_step, target: :blocked_step)
  end

  it "selects the landing exhaustion variant without flattening its recovery" do
    workflow = failed_workflow(reason: "landing_repair_flaky_retry_exhausted")

    expect(described_class.for(workflow)).to have_attributes(
      kind: "landing_repair_flaky_retry_exhausted", action: :rerun_iteration, target: :iteration
    )
  end

  it "resolves a queued step stranded behind a cancelled retry" do
    workflow = failed_workflow
    step = workflow.steps.create!(kind: "implement", position: 1, state: "queued")
    step.runs.create!(job: workflow.job, trigger_kind: workflow.trigger_kind, state: "failed", agent_provider: "codex")
    step.runs.create!(job: workflow.job, trigger_kind: workflow.trigger_kind, state: "cancelled",
      agent_provider: "codex", started_at: nil)

    expect(described_class.for(workflow)).to have_attributes(kind: "stranded_step", target: :stranded_step)
  end
end
