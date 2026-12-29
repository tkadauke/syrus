require "rails_helper"

RSpec.describe RetryJobs::Modes::RerunGraders do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(user:, repository:, state: "failed") }
  let(:workflow) do
    Workflow.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "failed",
      started_at: 2.minutes.ago, finished_at: 1.minute.ago, cleaned_up_at: Time.current,
      failure_reason: StepDispatcher::LOOP_EXHAUSTED_AFTER_GRADER_FAILURE)
  end
  let(:iteration) { { loop_id: "grade", iteration: 3 } }
  let(:fanout) { workflow.steps.create!(**iteration, kind: "grader_fanout", position: 1, state: "succeeded") }
  let(:snapshot) do
    WorkflowSourceSnapshots.record!(workflow:, creator_step: fanout, source_ref: "refs/syrus/source-snapshots/runs/1",
      source_sha: "a" * 40, tree_sha: "b" * 40)
  end
  let(:mode) { described_class.new(job:, source_workflow_id: workflow.id) }
  let(:publisher) { WorkflowSourceSnapshots::RerunPublisher }

  def shard(position, state: "failed", agent_outcome: nil, **facts)
    step = workflow.steps.create!(**iteration, kind: "grader", position:, state:,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "name" => "check-#{position}", "required" => true, "source_snapshot_id" => snapshot.id,
        "source_snapshot" => snapshot.attributes.slice("id", "source_ref", "source_sha", "tree_sha") }.merge(facts.stringify_keys))
    step.runs.create!(job:, trigger_kind: "initial", state:, agent_outcome:)
    step
  end

  before do
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    allow(publisher).to receive(:ensure!)
    @timeout = shard(2, timed_out: true)
    @collector = workflow.steps.create!(**iteration, kind: "grader_collect", position: 9, state: "failed",
      details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true })
  end

  it "reopens only failed shards and their barrier after cleanup and loop exhaustion" do
    red = shard(3, exit_code: 1, output: "failure")
    infra = shard(4, agent_outcome: "worker_died")
    green = shard(5, state: "succeeded")
    cancelled = shard(6, state: "cancelled")
    silent = shard(7, silent_timed_out: true)
    earlier = shard(8, timed_out: true)
    earlier.update!(iteration: 2)
    expect(workflow.retry_available?).to be(false)
    expect(mode.preflight.details.fetch("grader_step_ids")).to eq([ @timeout.id, red.id, infra.id, silent.id ])
    expect { @result = mode.execute }.to change(Run, :count).by(4)
    expect(@result).to be_success
    expect(publisher).to have_received(:ensure!).with(snapshot:, run: @timeout.runs.order(:id).first)
    expect(workflow.reload).to be_running
    expect(@collector.reload).to be_queued
    expect(@collector.details).not_to have_key(Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY)
    expect(fanout.reload).to be_succeeded
    [ @timeout, red, infra, silent ].each do |step|
      expect(step.reload).to be_queued
      expect(step.runs.active.count).to eq(1)
      expect(step.details).to include("source_snapshot_id" => snapshot.id)
      expect(step.details.keys & %w[exit_code output timed_out silent_timed_out]).to be_empty
    end
    [ green, cancelled, earlier ].each { |step| expect(step.runs.count).to eq(1) }
  end

  it "requires a capable worker for every selected shard" do
    other = shard(4, timed_out: true)
    allow(RunQueueResolver).to receive(:resolve_candidate) { |step:, **| double(blocked?: step == other) }
    expect(mode.execute.reason_code).to eq("no_capable_worker")
    expect(publisher).not_to have_received(:ensure!)
  end

  it "refuses mixed snapshot evidence, including a pass from another revision" do
    green = shard(4, state: "succeeded")
    green.update!(details: green.details.merge("source_snapshot_id" => snapshot.id + 1))
    expect(mode.preflight).not_to be_eligible
  end

  it "rechecks the batch after publication before reopening any shard" do
    allow(publisher).to receive(:ensure!) { shard(4, timed_out: true) }
    expect(mode.execute).not_to be_success
    expect(workflow.reload).to be_failed
    expect(@timeout.reload).to be_failed
  end

  it "refuses a superseded iteration even when the newer one has no failure yet" do
    workflow.steps.create!(kind: "grader_fanout", position: 10, loop_id: fanout.loop_id, iteration: 4)
    expect(mode.preflight).not_to be_eligible
  end

  it "refuses an active run on a sibling" do
    @timeout.latest_run.update_columns(state: "running")
    expect(mode.execute.reason_code).to eq("active_run")
    expect(publisher).not_to have_received(:ensure!)
  end

  it "fails closed on unavailable source" do
    allow(publisher).to receive(:ensure!).and_raise(WorkflowSourceSnapshots::InfrastructureStateError)
    expect { expect(mode.execute.reason_code).to eq("source_unavailable") }.not_to change(Run, :count)
    expect(workflow.reload).to be_failed
  end
end
