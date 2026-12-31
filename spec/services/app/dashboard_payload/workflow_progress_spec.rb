require "rails_helper"

RSpec.describe App::DashboardPayload::WorkflowProgress do
  let_it_be(:workflow) { Workflow.create!(job: Factories.job_record, trigger_kind: "initial", state: "running") }

  def add(kind, state, position, loop_id: nil, iteration: 1, details: {})
    workflow.steps.create!(kind:, state:, position:, loop_id:, iteration:, details:)
  end

  def progress
    described_class.for_workflows([ workflow ])[workflow.id]
  end

  it "keeps the original implementation and counts a dynamic grade loop once through repairs and partial reruns" do
    10.times { |i| add("prepare", "succeeded", i) }
    add("implement", "succeeded", 10, loop_id: "checks")
    fanout = add("grader_fanout", "running", 11, loop_id: "checks")
    collect = add("grader_collect", "queued", 140, loop_id: "checks")
    summary = add("summarize", "queued", 150)
    7.times { |i| add("push", "queued", 151 + i) }
    base = { step: "grade_loop", completed: 11, total: 20 }
    expect(progress).to eq(base)

    fanout.update_columns(state: "succeeded")
    Step.insert_all!(128.times.map do |i|
      { workflow_id: workflow.id, kind: "grader", loop_id: "checks", position: 12 + i,
        state: i < 87 ? "succeeded" : "queued", details: {}, depends_on_ids: [] }
    end)
    expect(progress).to eq(base.merge(graders: { completed: 87, total: 128 }))
    workflow.steps.where(kind: "grader", state: "queued").update_all(state: "failed")
    expect(progress).to eq(base.merge(graders: { completed: 128, total: 128 }))

    collect.update_columns(state: "failed")
    expect(progress).to eq(base.merge(graders: { completed: 128, total: 128 }))
    round = { loop_id: "checks", iteration: 2 }
    repair = add("implement", "running", 141, **round)
    add("grader_fanout", "queued", 142, **round)
    retry_collect = add("grader_collect", "queued", 144, **round)
    expect(progress).to eq(base.merge(repair_round: 1))

    repair.update_columns(state: "succeeded")
    workflow.steps.where(position: 142).update_all(state: "succeeded")
    grader = add("grader", "running", 143, **round)
    expect(progress).to eq(base.merge(graders: { completed: 0, total: 1 }))
    grader.update_columns(state: "succeeded")
    retry_collect.update_columns(state: "succeeded")
    summary.update_columns(state: "running")
    expect(progress).to eq(step: "summarize", completed: 12, total: 20)
  end

  it "separates grading phases, unrelated review steps and benign skips, omitting replaced work" do
    add("prepare", "skipped", 0)
    add("grader_fanout", "succeeded", 1)
    add("grader_collect", "succeeded", 2)
    add("adversarial_review", "succeeded", 3, loop_id: "review")
    add("implement", "succeeded", 4, loop_id: "review", iteration: 2)
    add("grader_collect", "failed", 5, loop_id: "old", details: { "superseded_by_manual_grade_loop_restart" => true })
    add("grader_fanout", "running", 6, loop_id: "new")
    add("grader_collect", "queued", 7, loop_id: "new")
    add("push", "cancelled", 8)
    expect(progress).to eq(step: "grade_loop", completed: 4, total: 5)
  end

  it "requires an explicit retirement for a skipped retry barrier and keeps independent loops separate" do
    add("grader_fanout", "skipped", 1, loop_id: "before")
    barrier = add("grader_collect", "skipped", 2, loop_id: "before")
    add("grader_fanout", "succeeded", 3, loop_id: "after")
    add("grader", "running", 4, loop_id: "after")
    add("grader_collect", "queued", 5, loop_id: "after")
    expect(progress).to include(completed: 0, total: 2)
    barrier.update_columns(details: { Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true })
    expect(progress).to eq(step: "grade_loop", completed: 1, total: 2, graders: { completed: 0, total: 1 })
  end

  it "ignores superseded failed attempts and stale queued graders" do
    add("push", "failed", 0, details: { "try_branch_expanded" => true })
    add("grader_fanout", "succeeded", 1, loop_id: "a")
    add("grader", "queued", 2, loop_id: "a")
    add("grader_collect", "failed", 3, loop_id: "a")
    add("landing_fix", "queued", 4, loop_id: "a", iteration: 2)
    add("grader_fanout", "queued", 5, loop_id: "a", iteration: 2)
    add("grader_collect", "queued", 6, loop_id: "a", iteration: 2)
    expect(progress).to eq(step: "grade_loop", completed: 0, total: 1, repair_round: 1)
  end

  it "counts only the replacement preflight grader and waits for its collector" do
    add("preflight_grader_fanout", "succeeded", 0)
    original = add("preflight_grader", "failed", 1, details: { "name" => "tests" })
    add("preflight_grader_collect", "succeeded", 2)
    retry_step = add("preflight_grader", "running", 3,
      details: { "name" => "tests", "retry_of_step_id" => original.id, "infrastructure_retry_attempt" => 1 })
    collector = add("preflight_grader_collect", "queued", 4)
    add("implement", "queued", 5)

    base = { step: "grade_loop", completed: 0, total: 2 }
    expect(progress).to eq(base.merge(graders: { completed: 0, total: 1 }))
    retry_step.update_columns(state: "succeeded")
    expect(progress).to eq(base.merge(graders: { completed: 1, total: 1 }))
    collector.update_columns(state: "succeeded")
    expect(progress).to eq(step: "implement", completed: 1, total: 2)
  end

  it "keeps a transient check-only rerun inside grading without announcing a repair" do
    add("generate", "succeeded", 0, loop_id: "landing")
    add("grader_fanout", "succeeded", 1, loop_id: "landing")
    add("grader", "failed", 2, loop_id: "landing")
    add("grader_collect", "failed", 3, loop_id: "landing",
      details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true })
    round = { loop_id: "landing", iteration: 2 }
    generate = add("generate", "running", 4, **round)
    fanout = add("grader_fanout", "queued", 5, **round)
    add("grader_collect", "queued", 7, **round)
    add("push", "queued", 8)

    base = { step: "grade_loop", completed: 1, total: 3 }
    expect(progress).to eq(base)
    generate.update_columns(state: "succeeded")
    fanout.update_columns(state: "succeeded")
    add("grader", "running", 6, **round)
    expect(progress).to eq(base.merge(graders: { completed: 0, total: 1 }))
  end

  it "omits empty, terminal and inactive workflows" do
    expect(progress).to be_nil
    add("implement", "succeeded", 1)
    expect(progress).to be_nil
    add("push", "queued", 2)
    workflow.update_columns(state: "succeeded")
    expect(progress).to be_nil
  end
end
