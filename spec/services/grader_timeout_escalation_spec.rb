require "rails_helper"

RSpec.describe GraderTimeoutEscalation do
  let(:job) { Factories.job_record(state: "running") }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "initial", state: "running") }

  def grader!(iteration:, tree: "tree-1", selection: "focused-fp", timed_out: true, escalated: nil, name: "rspec-focused")
    details = {
      "name" => name, "required" => true, "command" => "bin/rspec-focused",
      "timed_out" => timed_out, "exit_code" => timed_out ? 124 : 1,
      "source_snapshot" => { "tree_sha" => tree }.compact,
      "target_fingerprints" => { "command_fingerprint" => selection }
    }
    details[described_class::DETAIL_KEY] = escalated if escalated
    step = workflow.steps.create!(kind: "grader", position: iteration * 10, iteration:, loop_id: "grade-loop",
      state: "failed", details:)
    run = step.runs.create!(job:, trigger_kind: workflow.trigger_kind, state: "failed", iteration:)
    if timed_out
      run.create_run_failure_classification!(classification: "timeout", retryable: true, confidence: 1.0,
        classified_at: Time.current)
    end
    step
  end

  def collect(iteration)
    workflow.steps.create!(kind: "grader_collect", position: iteration * 10 + 5, iteration:, loop_id: "grade-loop")
  end

  def repeated(iteration, grader)
    described_class.new(collect_step: collect(iteration)).repeated([ grader ])
  end

  it "lets the first timeout on a tree regrade" do
    expect(repeated(1, grader!(iteration: 1))).to be_empty
  end

  it "escalates the second back-to-back timeout on the same tree and selection" do
    grader!(iteration: 1)
    current = grader!(iteration: 2)

    expect(repeated(2, current)).to contain_exactly(
      [ current, include("reason" => "unchanged_regrade_timed_out_again", "timed_out_attempts" => 2) ]
    )
  end

  it "does not escalate across a changed tree, a changed selection, or a gap in the attempts" do
    grader!(iteration: 1, tree: "tree-0")
    expect(repeated(2, grader!(iteration: 2))).to be_empty

    grader!(iteration: 3, selection: "other-fp")
    expect(repeated(4, grader!(iteration: 4))).to be_empty

    grader!(iteration: 5)
    expect(repeated(7, grader!(iteration: 7))).to be_empty
  end

  it "does not escalate a timeout after a real failure of the same grader" do
    grader!(iteration: 1, timed_out: false)

    expect(repeated(2, grader!(iteration: 2))).to be_empty
  end

  it "cannot prove a repetition for a grader that recorded no tree" do
    grader!(iteration: 1, tree: nil)

    expect(repeated(2, grader!(iteration: 2, tree: nil))).to be_empty
  end

  it "escalates at once when the repair handed an escalated timeout still times out" do
    grader!(iteration: 2, escalated: { "reason" => "unchanged_regrade_timed_out_again" })
    current = grader!(iteration: 3, tree: "repaired-tree")

    expect(repeated(3, current)).to contain_exactly([ current, include("reason" => "repair_did_not_stop_timeout") ])
  end

  it "gives every escalated timeout of a grader the same failing identity" do
    first = grader!(iteration: 1, tree: "a")
    second = grader!(iteration: 2, tree: "b")

    expect(described_class.failing_identity(first)).to eq(described_class.failing_identity(second))
  end
end
