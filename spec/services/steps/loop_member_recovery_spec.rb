require "rails_helper"

RSpec.describe "grade and preflight recovery families" do
  def step(workflow, kind:, position:, iteration: 2, loop_id: nil, state: "failed")
    workflow.steps.create!(kind:, position:, iteration:, loop_id:, state:)
  end

  it "declares every grade-loop handler and distinguishes exhaustion from iteration reruns" do
    handlers = %w[
      grade grader_fanout grader grader_collect builder_fanout format generate
      apply_suggestions dependency_audit
    ].map { |kind| Step::Kind.handler_for(kind) }

    expect(handlers).to all(be < Steps::GradeLoopMember)
    expect(handlers.map { |handler| handler.recovery_for(:grader_failure) })
      .to all(have_attributes(with: :repair_with, target: :loop_start, guidance: :required))
    expect(Steps::GraderCollect.recovery_for(:loop_exhausted_after_grader_failure)).to have_attributes(
      with: :restart_grade_loop, target: :loop_start, guidance: :required
    )
    expect(Steps::GraderCollect.recovery_for(:landing_repair_flaky_retry_exhausted)).to have_attributes(
      with: :rerun_iteration, target: :iteration, guidance: :none
    )
    expect(Steps::GraderCollect.recovery_for(:grader_timeout_repeated)).to have_attributes(
      with: :repair_with, automatic: false, session: :fresh,
      target: :loop_start, guidance: :required
    )
    expect(Steps::Grader.recovery_for(:git_transport_transient)).to have_attributes(
      with: :rerun_iteration, automatic: true, target: :iteration
    )
  end

  it "resolves a grade-loop member to its iteration fanout without kind-name dispatch" do
    workflow = Workflow.create!(job: Factories.job_record, trigger_kind: "initial")
    fanout = step(workflow, kind: "grader_fanout", position: 10, loop_id: "grade-loop", state: "succeeded")
    grader = step(workflow, kind: "grader", position: 11, loop_id: "grade-loop")
    step(workflow, kind: "grader_collect", position: 12, loop_id: "grade-loop", state: "cancelled")

    expect(Steps::Grader.recovery_target_for(grader, target: :iteration)).to eq(fanout)
  end

  it "keeps preflight members in their own family and targets the preflight start" do
    handlers = %w[preflight_grader_fanout preflight_grader preflight_grader_collect]
      .map { |kind| Step::Kind.handler_for(kind) }
    workflow = Workflow.create!(job: Factories.job_record, trigger_kind: "main_grader")
    fanout = step(workflow, kind: "preflight_grader_fanout", position: 1, state: "succeeded")
    grader = step(workflow, kind: "preflight_grader", position: 2)

    expect(handlers).to all(be < Steps::PreflightLoopMember)
    expect(handlers.map(&:recovery_loop_family)).to all(eq(:preflight))
    expect(Steps::PreflightGrader.recovery_target_for(grader, target: :loop_start)).to eq(fanout)
  end
end
