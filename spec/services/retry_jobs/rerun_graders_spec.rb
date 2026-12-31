require "rails_helper"

RSpec.describe RetryJobs::Modes::RerunGraders do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:job) { Factories.job_record(user:, repository:, state: "failed") }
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

  let(:timeout_shard) { shard(2, timed_out: true) }

  before do
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    allow(publisher).to receive(:ensure!)
    timeout_shard
    @collector = workflow.steps.create!(**iteration, kind: "grader_collect", position: 9, state: "failed",
      details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true })
  end

  it "dispatches the automatic rerun against the verified batch before requesting an override" do
    run = timeout_shard.latest_run
    run.create_run_failure_classification!(classification: "timeout", retryable: true, provenance: "structured", classified_at: Time.current)
    result = WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true)
    expect(result.repair_plans.map(&:action)).to include("rerun_graders")
    attempt = job.auto_retry_attempts.sole
    expect(attempt.retry_kind).to eq("rerun_graders")
    expect { AutoRetryJob.perform_now(attempt.id) }.to change { timeout_shard.runs.active.count }.from(0).to(1)
    expect(attempt.reload.performed_at).to be_present
  end

  context "with the Lean grader rerun fixture" do
    let(:timeout_shard) { nil }

    facts = {
      "passed" => { state: "succeeded", exit_code: 0 },
      "cancelled" => { state: "cancelled" },
      "inconclusive" => { timed_out: true },
      "infrastructure_failed" => { agent_outcome: "worker_died" },
      "test_failed" => { exit_code: 1, output: "red" }
    }
    FormalConformance.cases("grader_rerun").each do |row|
      it "matches #{row.fetch("outcomes").join(", ")} with same snapshot #{row.fetch("same_snapshot")}" do
        members = row.fetch("outcomes").each_with_index.map do |outcome, index|
          step = shard(index + 2, outcome:, **facts.fetch(outcome))
          expect(GraderOutcome.for_step(step).outcome).to eq(outcome)
          step
        end
        unless row.fetch("same_snapshot")
          members.last.update!(details: members.last.details.merge("source_snapshot_id" => snapshot.id + 1))
        end
        previous = members.map(&:details)
        expect(mode.execute.success?).to eq(row.fetch("eligible"))
        members.each_with_index do |step, index|
          if row.fetch("reopened").fetch(index)
            expect(step.reload).to be_queued
            expect(step.runs.active.count).to eq(1)
            expect(step.details.keys & %w[outcome exit_code output timed_out]).to be_empty
          else
            expect(step.reload.details).to eq(previous[index])
            expect(step.runs.count).to eq(1)
          end
        end
      end
    end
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
    expect(mode.preflight.details.fetch("grader_step_ids")).to eq([ timeout_shard.id, red.id, infra.id, silent.id ])
    expect { @result = mode.execute }.to change(Run, :count).by(4)
    expect(@result).to be_success
    expect(publisher).to have_received(:ensure!).with(snapshot:, run: timeout_shard.runs.order(:id).first)
    expect(workflow.reload).to be_running
    expect(@collector.reload).to be_queued
    expect(@collector.details).not_to have_key(Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY)
    expect(fanout.reload).to be_succeeded
    [ timeout_shard, red, infra, silent ].each do |step|
      expect(step.reload).to be_queued
      expect(step.runs.active.count).to eq(1)
      expect(step.details).to include("source_snapshot_id" => snapshot.id)
      expect(step.details.keys & %w[exit_code output timed_out silent_timed_out]).to be_empty
    end
    [ green, cancelled, earlier ].each { |step| expect(step.runs.count).to eq(1) }
  end

  def availability_queries
    queries = []
    record = lambda do |event|
      payload = event.payload
      queries << payload[:sql] unless payload[:cached] || payload[:name] == "SCHEMA"
    end
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") do
      ActiveRecord::Base.uncached do
        expect(Repairs::Availability.new(job, workflow:).rerun_graders).to be_available
      end
    end
    queries
  end

  context "with a live worker" do
    def live_worker(hostname, queue, capabilities)
      ensure_solid_queue_test_tables!
      SolidQueue::Process.create!(hostname:, name: "#{hostname}:1", kind: "Worker", pid: 123,
        last_heartbeat_at: Time.current, metadata: { "queues" => [ queue ], "worker_storage_key" => "disk-#{hostname}" })
      InstanceVersion.create!(hostname:, role: "worker", version: "abc1234", capabilities:,
        started_at: 1.hour.ago, last_heartbeat_at: Time.current)
    end

    before do
      live_worker("grader-host", "runs", { "os" => [ "linux" ] })
      timeout_shard.update!(details: timeout_shard.details.merge("required_capabilities" => { "os" => [ "linux" ] }))
    end

    def record_gap(target)
      WorkerEnvironmentGap.record!(hostname: "grader-host", repository_id: repository.id,
        missing_kind: "executable", missing_name: "node", evidence: { "prepare_target" => target })
    end

    it "checks worker availability and failed shard evidence in a constant number of queries" do
      live_worker("mac", "runs-macos-arm64", { "os" => [ "macos" ], "arch" => [ "arm64" ] })
      record_gap("//other:prepare")
      availability_queries # Warm association metadata before measuring.
      single = availability_queries
      added = (3..7).map do |position|
        shard(position, exit_code: 1, output: "failed", prepare_targets: [ { "target_label" => "//a#{position}:prepare" } ])
      end
      expect(Repairs::GraderRerun.for(workflow, @collector).shards).to match_array([ timeout_shard, *added ])
      expect(availability_queries.size).to be <= single.size
    end

    it "refreshes macOS drain state between the offer and execution" do
      live_worker("mac", "runs-macos-arm64", { "os" => [ "macos" ], "arch" => [ "arm64" ] })
      shard(3, timed_out: true, required_capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ] })
      expect(mode.preflight).to be_eligible
      MacosWorkerDrain.create!(worker_storage_key: "disk-mac")
      expect(mode.execute.reason_code).to eq("no_capable_worker")
      expect(publisher).not_to have_received(:ensure!)
    end

    it "rechecks target-specific gaps under the lock after publishing" do
      shard(3, timed_out: true, prepare_targets: [ { "target_label" => "//web:prepare" } ])
      expect(mode.preflight).to be_eligible
      allow(publisher).to receive(:ensure!) { record_gap("//web:prepare") }
      expect(mode.execute.reason_code).to eq("no_capable_worker")
      expect(workflow.reload).to be_failed
    end
  end

  it "uses the latest failed attempt and external output just like single-step classification" do
    red = shard(3, exit_code: 1, output: "failed")
    infra = shard(4, exit_code: 1, output: "failed")
    infra.runs.create!(job:, trigger_kind: "initial", state: "failed").create_run_failure_classification!(
      classification: "worker_died", retryable: true, classified_at: Time.current
    )
    infra.runs.create!(job:, trigger_kind: "initial", state: "cancelled")
    steps = [ red, infra ].map(&:reload)
    results = GraderOutcome.for_failed_steps(steps)
    expect(results.transform_values(&:outcome)).to eq(red.id => "test_failed", infra.id => "infrastructure_failed")
    steps.each { |step| expect(results.fetch(step.id)).to eq(GraderOutcome.for_step(step)) }
  end

  it "requires a capable worker for every selected shard" do
    other = shard(4, timed_out: true)
    expect(mode.preflight).to be_eligible
    allow(RunQueueResolver).to receive(:resolve_candidate).and_call_original
    blocked = RunQueueResolver::Decision.new(queue_name: nil, requirements: {}, sticky_resume: false,
      blocked_reason: RunQueueResolver::BLOCKED_OUTCOME, details: {})
    allow(RunQueueResolver).to receive(:resolve_candidate).with(hash_including(step: other)).and_return(blocked)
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
    expect(timeout_shard.reload).to be_failed
  end

  it "refuses a superseded iteration even when the newer one has no failure yet" do
    workflow.steps.create!(kind: "grader_fanout", position: 10, loop_id: fanout.loop_id, iteration: 4)
    expect(mode.preflight).not_to be_eligible
  end

  it "refuses an active run on a sibling" do
    timeout_shard.latest_run.update_columns(state: "running")
    expect(mode.execute.reason_code).to eq("active_run")
    expect(publisher).not_to have_received(:ensure!)
  end

  it "fails closed on unavailable source" do
    allow(publisher).to receive(:ensure!).and_raise(WorkflowSourceSnapshots::InfrastructureStateError)
    expect { expect(mode.execute.reason_code).to eq("source_unavailable") }.not_to change(Run, :count)
    expect(workflow.reload).to be_failed
  end
end
