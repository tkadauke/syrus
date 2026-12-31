require "rails_helper"

# A distributed grading round starts every grader at once and its collect
# waits for all of them. A round that failed on a quick consistency check in
# its first minutes still held its landing slot until the slowest shard
# finished, half an hour or more later. A fail_fast grader ends the round as
# soon as it proves a failure.
RSpec.describe GraderFailFast do
  let_it_be(:job) { Factories.job }
  let(:workflow) { job.workflows.last }
  let!(:fanout) { workflow.steps.create!(kind: "grader_fanout", position: 10, state: "succeeded") }
  let(:gate) { grader("rspec-consistency", position: 11, state: "running", fail_fast_phases: [ "landing" ]) }
  let!(:queued_shard) { grader("rspec-ci-1-of-2", position: 12, state: "queued") }
  let!(:running_shard) { grader("rspec-ci-2-of-2", position: 13, state: "running") }
  let!(:finished_grader) { grader("eslint", position: 14, state: "succeeded") }
  let!(:collect) do
    workflow.steps.create!(kind: "grader_collect", position: 15, state: "queued",
                           depends_on_ids: [ gate, queued_shard, running_shard, finished_grader ].map(&:id))
  end
  let!(:queued_run) { run_for(queued_shard, state: "queued") }
  let!(:running_run) { run_for(running_shard, state: "running") }
  let!(:shard_process) do
    SpawnedProcess.create!(kind: "grader", command: "bundle exec parallel_rspec", hostname: "worker-a",
                           started_at: 2.minutes.ago, run: running_run)
  end
  let(:failed) { outcome(exit_code: 1, output: "Failures:\n  1) layers are respected\n") }

  before { workflow.update_columns(state: "running", started_at: 10.minutes.ago) }

  def grader(name, position:, state:, phase: "landing", required: true, fail_fast_phases: nil, depends_on: [ fanout ])
    details = { "name" => name, "command" => "bundle exec rspec", "required" => required, "phase" => phase }
    details[GraderFailFast::PHASES_KEY] = fail_fast_phases if fail_fast_phases
    workflow.steps.create!(kind: "grader", position: position, state: state, details: details,
                           depends_on_ids: depends_on.map(&:id))
  end

  def run_for(step, state:)
    step.runs.create!(job: job, user: job.user, trigger_kind: workflow.trigger_kind,
                      agent_provider: workflow.agent_provider, state: state)
  end

  def outcome(**details)
    GraderOutcome.call(details: details, state: "failed")
  end

  def stop!(step = gate, with: failed)
    described_class.call(step: step, outcome: with)
  end

  it "stops the round's unfinished graders and leaves the round to its collect" do
    expect(stop!).to contain_exactly("rspec-ci-1-of-2", "rspec-ci-2-of-2")

    [ queued_shard, running_shard ].each do |shard|
      expect(shard.reload).to have_attributes(state: "cancelled", cancellation_reason: GraderFailFast::CANCELLATION_REASON)
    end
    expect([ queued_run.reload, running_run.reload ]).to all(be_cancelled)
    expect(finished_grader.reload).to be_succeeded
    # Nothing cascades: the collect still runs, and judges the round on the
    # fail-fast grader's failure.
    expect(collect.reload).to be_queued
    expect(workflow.reload).to be_running
  end

  it "asks a stopped grader's running process to stop" do
    stop!

    expect(shard_process.reload.kill_requested_at).to be_present
  end

  it "records which grader stopped which" do
    stop!

    expect(gate.reload.details[GraderFailFast::STOPPED_KEY]).to include(
      "graders" => contain_exactly("rspec-ci-1-of-2", "rspec-ci-2-of-2"),
      "step_ids" => contain_exactly(queued_shard.id, running_shard.id)
    )
    expect(queued_shard.reload.details[GraderFailFast::STOPPED_BY_KEY]).to include(
      "grader" => "rspec-consistency", "step_id" => gate.id
    )
  end

  it "records the stop as the system's, with its reason, on every stopped Step and Run" do
    stop!

    [ queued_shard, running_shard, queued_run, running_run ].each do |subject|
      transition = StateTransition.where(subject: subject, to_state: "cancelled").sole
      expect(transition).to have_attributes(source: "system")
      expect(transition.metadata).to include("reason_key" => "fail_fast", "fail_fast_step_id" => gate.id)
    end
  end

  # The phases a grader fails fast in are its own: main grading and review
  # keep every grader's evidence.
  it "does nothing in a phase the grader does not fail fast in" do
    ci_gate = grader("rspec-consistency-ci", position: 16, state: "running", phase: "ci", fail_fast_phases: [ "landing" ])

    expect(stop!(ci_gate)).to be_empty
    expect(queued_shard.reload).to be_queued
  end

  it "does nothing for a grader not marked fail_fast" do
    expect(stop!(queued_shard)).to be_empty
    expect(running_shard.reload).to be_running
  end

  # A timeout, a dead worker or a missing exit status is no verdict on the
  # tree; the other graders' evidence is still needed.
  it "does nothing when the failure is not a genuine test failure" do
    expect(stop!(with: outcome(exit_code: 124, timed_out: true))).to be_empty
    expect(stop!(with: outcome(exit_code: nil))).to be_empty
    expect(queued_shard.reload).to be_queued
    expect(running_shard.reload).to be_running
  end

  it "does nothing for an optional grader, whose failure does not fail the round" do
    gate.update!(details: gate.details.merge("required" => false))

    expect(stop!).to be_empty
    expect(queued_shard.reload).to be_queued
  end

  # A chained round starts each grader after the one before it: nothing
  # behind this one has started.
  it "does nothing in a sequential round" do
    chained = grader("rspec-consistency-chained", position: 16, state: "running", fail_fast_phases: [ "landing" ], depends_on: [ finished_grader ])

    expect(stop!(chained)).to be_empty
    expect(queued_shard.reload).to be_queued
  end

  # Two quick checks failing at once would otherwise cancel each other's
  # verdict.
  it "leaves the round's other fail-fast graders to finish" do
    other_gate = grader("frontend-consistency", position: 16, state: "running", fail_fast_phases: [ "landing" ])

    stop!

    expect(other_gate.reload).to be_running
    expect(queued_shard.reload).to be_cancelled
  end

  it "does nothing once the Workflow has ended" do
    workflow.update_columns(state: "cancelled", finished_at: Time.current)

    expect(stop!).to be_empty
    expect(queued_shard.reload).to be_queued
  end

  # The collect accepted the earlier failure (inherited or known), but the
  # graders it stopped made that round inconclusive, so it was regraded. Firing
  # again would regrade it until the loop ran out of iterations.
  context "after a stop whose failure the collect accepted" do
    def stopped_round!(step, accepted:)
      details = step.details.merge(GraderFailFast::STOPPED_KEY => { "graders" => [ "rspec-ci-1-of-2" ] })
      details["accepted_failure"] = { "adjudicator" => "inherited_grader_failure" } if accepted
      step.update!(details: details)
    end

    def regraded_gate
      grader("rspec-consistency", position: 20, state: "running", fail_fast_phases: [ "landing" ])
    end

    it "does not fire in a later round" do
      stopped_round!(gate, accepted: true)

      expect(stop!(regraded_gate)).to be_empty
      expect(queued_shard.reload).to be_queued
    end

    it "does not fire when the regrade reopened the same Step" do
      stopped_round!(gate, accepted: true)

      expect(stop!).to be_empty
      expect(queued_shard.reload).to be_queued
    end

    it "fires again after a stopped round whose failure went to repair" do
      stopped_round!(gate, accepted: false)

      expect(stop!(regraded_gate)).to contain_exactly("rspec-ci-1-of-2", "rspec-ci-2-of-2")
    end
  end

  describe ".marked?" do
    it "is true only in the phases listed" do
      expect(described_class.marked?(gate)).to be(true)
      expect(described_class.marked?(queued_shard)).to be(false)
      gate.update!(details: gate.details.merge("phase" => "review"))
      expect(described_class.marked?(gate)).to be(false)
    end
  end
end
