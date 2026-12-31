require "rails_helper"

RSpec.describe GraderFanoutAdmission, :ci_only do
  include ActiveJob::TestHelper

  let_it_be(:job) { Factories.job }
  let(:workflow) { job.workflows.last }

  before do
    Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
      feature.category = "Operations"
      feature.name = "Distributed workflow DAG"
    end.update!(enabled: true)
    Feature.clear_enabled_cache!
    job.repository.update!(distributed_workflow_dag_enabled: true)
  end

  def grader_steps(count)
    count.times.map do |index|
      workflow.steps.create!(
        kind: "grader",
        position: 100 + index,
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT
      )
    end
  end

  # Regression: the rspec shards -- the longest graders, last to finish in most
  # landing rounds -- were released in position order behind short plugin
  # graders, putting their queue wait on the critical path.
  it "releases whole-host graders ahead of the rest when capacity is short" do
    small = grader_steps(4)
    shard = workflow.steps.create!(
      kind: "grader", position: 200, placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "name" => "rspec-ci-1-of-8", "resources" => { "cpu" => "all", "cpu_min" => 2 } }
    )
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(2)

    decision = described_class.call(workflow: workflow, steps: small + [ shard ])

    expect(decision.steps.first).to eq(shard)
    expect(decision.steps.size).to eq(2)
  end

  # A fail-fast grader is the short check whose failure ends its round: every
  # minute it waits in the queue, the round runs on before it can fail.
  describe "a fail-fast grader" do
    let(:shard) do
      workflow.steps.create!(
        kind: "grader", position: 100, placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        details: { "name" => "rspec-ci-1-of-8", "phase" => "landing", "resources" => { "cpu" => "all", "cpu_min" => 2 } }
      )
    end

    def gate(phase:)
      workflow.steps.create!(
        kind: "grader", position: 300, placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        details: { "name" => "rspec-consistency", "phase" => phase, GraderFailFast::PHASES_KEY => [ "landing" ] }
      )
    end

    before { allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(1) }

    it "is released first of all" do
      fail_fast = gate(phase: "landing")

      decision = described_class.call(workflow: workflow, steps: grader_steps(2) + [ shard, fail_fast ])

      expect(decision.steps).to eq([ fail_fast ])
    end

    it "waits its turn in a phase it does not fail fast in" do
      decision = described_class.call(workflow: workflow, steps: [ shard, gate(phase: "ci") ])

      expect(decision.steps).to eq([ shard ])
    end
  end

  it "releases only measured headroom from a large ready grader set" do
    steps = grader_steps(12)
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(3)

    decision = described_class.call(workflow: workflow, steps: steps)

    expect(decision.steps).to eq(steps.first(3))
    expect(decision).to have_attributes(capacity: 3, active_runs: 0, available_slots: 3, reason: "capacity_available")
  end

  it "uses published worker capacity and defers the fanout when that host becomes critical" do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
    SolidQueue::Process.create!(
      hostname: "grader-host",
      kind: "worker",
      last_heartbeat_at: Time.current,
      metadata: {
        "queues" => [ "runs" ],
        "capability_diagnostics" => {
          "admission_capacity" => {
            "host_compute_capacity" => 4
          }
        }
      },
      name: "grader-host:1",
      pid: 12_345,
      created_at: Time.current
    )
    steps = grader_steps(5)

    healthy = described_class.call(workflow: workflow, steps: steps)
    WorkerHostHealthSample.create!(
      hostname: "grader-host",
      role: "worker",
      version: "test",
      observed_at: Time.current,
      memory_used_percent: 99
    )
    pressured = described_class.call(workflow: workflow, steps: steps)

    # Two ready graders per CPU, with no reserve held back.
    expect(healthy).to have_attributes(capacity: 8, available_slots: 8)
    expect(healthy.steps).to match_array(steps)
    expect(pressured).to have_attributes(capacity: 0, available_slots: 0, reason: "grader_capacity_saturated")
    expect(pressured.steps).to be_empty
  end

  # Regression: SolidQueue process metadata never carries capability
  # diagnostics in production; workers publish them on InstanceVersion. Reading
  # only the metadata fell back to the deciding pod's own capacity, throttling
  # a fleet of grader hosts to one to four concurrent graders.
  it "counts capacity that workers publish on their instance records, once per host" do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
    %w[compute-a compute-b].each do |hostname|
      InstanceVersion.create!(
        hostname: hostname, role: "worker", version: "abc123",
        started_at: 1.minute.ago, last_heartbeat_at: Time.current,
        capability_diagnostics: {
          "admission_capacity" => {
            "host_compute_capacity" => 6
          }
        }
      )
      2.times do |index|
        SolidQueue::Process.create!(
          hostname: hostname, kind: "Worker", name: "#{hostname}:#{index}", pid: 100 + index,
          last_heartbeat_at: Time.current, created_at: Time.current,
          metadata: { "queues" => "runs", "polling_interval" => 0.1, "pool_size" => 1 }
        )
      end
    end
    allow(RunHostAdmissionCapacity).to receive(:host_compute_capacity).and_return(2)

    decision = described_class.call(workflow: workflow, steps: grader_steps(30))

    expect(decision).to have_attributes(capacity: 24, available_slots: 24)
    expect(decision.steps.size).to eq(24)
  end

  it "defers every ready grader while existing runnable graders saturate capacity" do
    steps = grader_steps(4)
    steps.first(2).each do |grader|
      grader.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "queued")
    end
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(2)

    decision = described_class.call(workflow: workflow, steps: steps.drop(2))

    expect(decision.steps).to be_empty
    expect(decision).to have_attributes(active_runs: 2, available_slots: 0, reason: "grader_capacity_saturated")
  end

  it "releases the next graders in position order when capacity becomes available" do
    steps = grader_steps(5)
    first_run = steps.first.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running")
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(2)

    saturated = described_class.call(workflow: workflow, steps: steps.drop(1))
    first_run.update!(state: "succeeded", finished_at: Time.current)
    resumed = described_class.call(workflow: workflow, steps: steps.drop(1))

    expect(saturated.steps).to eq([ steps.second ])
    expect(resumed.steps).to eq(steps.drop(1).first(2))
  end

  # Regression: admission held the AppSetting singleton's row lock while it
  # locked lineage and started Runs, so every settings write -- activating a
  # Mac worker release during a deploy among them -- timed out behind it.
  it "serializes on its own lock row instead of the AppSetting singleton" do
    step = workflow.steps.create!(kind: "grader", position: 300)
    settings = AppSetting.current
    allow(AppSetting).to receive(:current).and_return(settings)
    allow(settings).to receive(:with_lock).and_raise("admission must not lock the AppSetting row")

    decision = nil
    described_class.synchronize(workflow: workflow, steps: [ step ]) { |d| decision = d }

    expect(decision).to be_a(described_class::Decision)
    expect(InstanceLock.find_by(name: described_class::LOCK_NAME)).to be_present
  end

  it "serializes headroom observation and reservation across workflows" do
    workflows = [ workflow, Factories.job.workflows.last ]
    contenders = workflows.map.with_index do |candidate, index|
      candidate.steps.create!(kind: "grader", position: 200 + index)
    end
    lock = Mutex.new
    attempted = Queue.new
    allow(InstanceLock).to receive(:with_lock).and_call_original
    allow(InstanceLock).to receive(:with_lock).with(described_class::LOCK_NAME) do |&block|
      attempted << Thread.current
      lock.synchronize(&block)
    end
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(1)
    allow_any_instance_of(described_class).to receive(:fair_turn?).and_return(true)

    active = 0
    active_lock = Mutex.new
    allow_any_instance_of(described_class).to receive(:active_grader_runs) do
      active_lock.synchronize { active }
    end

    first_entered = Queue.new
    release_first = Queue.new
    results = Queue.new
    errors = Queue.new
    threads = workflows.zip(contenders).map.with_index do |(candidate, step), index|
      Thread.new do
        described_class.synchronize(workflow: candidate, steps: [ step ]) do |decision|
          if index.zero?
            first_entered << true
            release_first.pop
          end
          active_lock.synchronize { active += decision.steps.size }
          results << decision
        end
      rescue StandardError => e
        errors << e
      end.tap do |thread|
        expect(attempted.pop(timeout: 60)).to eq(thread), "workflow #{index} never attempted admission"
        raise "first workflow never entered admission" if index.zero? && !first_entered.pop(timeout: 60)
      end
    end

    # The second workflow has attempted admission but cannot observe the same
    # free slot while the first workflow is still reserving it.
    expect(results).to be_empty
    release_first << true
    threads.each_with_index { |thread, index| thread.join(60) || raise("workflow #{index} did not finish admission") }
    raise errors.pop unless errors.empty?

    decisions = threads.map { results.pop(true) }
    expect(decisions.sum { |decision| decision.steps.size }).to eq(1)
    expect(decisions.map(&:active_runs)).to contain_exactly(0, 1)
  ensure
    release_first&.close
  end

  it "materializes admitted Runs while holding the shared admission lock" do
    workflow.update_columns(state: "running")
    fanout = workflow.steps.create!(kind: "grader_fanout", position: 90, state: "succeeded", finished_at: Time.current)
    steps = grader_steps(2)
    fanout.update!(next_step: steps.first)
    steps.each { |grader| grader.update!(depends_on_ids: [ fanout.id ]) }
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(1)

    admitted_under_lock = []
    allow(InstanceLock).to receive(:with_lock).and_call_original
    allow(InstanceLock).to receive(:with_lock).with(described_class::LOCK_NAME) do |&block|
      before = Run.active.where(step: steps).ids
      block.call.tap { admitted_under_lock.concat(Run.active.where(step: steps).ids - before) }
    end

    StepDispatcher.advance_from(fanout, check_phase_admission: false)

    expect(admitted_under_lock).to eq([ Run.active.where(step: steps).sole.id ])
  end

  # The landing slot is single per repository, so every approved Job waits on
  # a merge train's graders; review and validation graders used to share the
  # queue with them on equal terms.
  it "gives a landing workflow the turn ahead of an earlier-deferred review workflow" do
    review_job = Factories.job
    review_workflow = review_job.workflows.last
    review_job.repository.update!(distributed_workflow_dag_enabled: true)
    review_workflow.update!(
      state: "running",
      artifacts: { "grader_fanout_admission" => { "deferred_at" => 10.minutes.ago.iso8601 } }
    )
    review_step = review_workflow.steps.create!(
      kind: "grader", position: 200, placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT
    )
    workflow.update!(state: "running", trigger_kind: "merge_train",
      artifacts: { "grader_fanout_admission" => { "deferred_at" => 1.minute.ago.iso8601 } })
    landing_graders = grader_steps(1)
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(1)

    landing = described_class.call(workflow: workflow, steps: landing_graders)
    review = described_class.call(workflow: review_workflow, steps: [ review_step ])

    expect(landing.steps).to eq(landing_graders)
    expect(review).to have_attributes(steps: [], reason: "waiting_for_fair_turn")
  end

  it "gives an older deferred workflow the next available turn" do
    older_job = Factories.job
    older_workflow = older_job.workflows.last
    older_job.repository.update!(distributed_workflow_dag_enabled: true)
    older_workflow.update!(
      state: "running",
      artifacts: {
        "grader_fanout_admission" => {
          "deferred_at" => 2.minutes.ago.iso8601,
          "ready_count" => 2,
          "released_count" => 1
        }
      }
    )
    older_workflow.steps.create!(
      kind: "grader",
      position: 200,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT
    )
    candidate = grader_steps(1).first
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(1)

    waiting = described_class.call(workflow: workflow, steps: [ candidate ])
    older_workflow.update!(artifacts: older_workflow.artifacts.deep_merge(
      "grader_fanout_admission" => { "deferred_at" => 1.minute.from_now.iso8601 }
    ))
    admitted = described_class.call(workflow: workflow, steps: [ candidate ])

    expect(waiting).to have_attributes(reason: "waiting_for_fair_turn", steps: [])
    expect(admitted.steps).to eq([ candidate ])
  end

  # Regression: a landing train's graders waited behind a main-branch grader
  # whose last grader never got admitted, with the whole fleet idle.
  it "lends spare capacity beyond what older deferred workflows still need" do
    older_job = Factories.job
    older_workflow = older_job.workflows.last
    older_job.repository.update!(distributed_workflow_dag_enabled: true)
    older_workflow.update!(
      state: "running",
      artifacts: { "grader_fanout_admission" => { "deferred_at" => 10.minutes.ago.iso8601 } }
    )
    2.times do |index|
      older_workflow.steps.create!(
        kind: "grader", position: 200 + index,
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT
      )
    end
    candidates = grader_steps(3)

    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(20)
    roomy = described_class.call(workflow: workflow, steps: candidates)
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(4)
    partial = described_class.call(workflow: workflow, steps: candidates)
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(2)
    contended = described_class.call(workflow: workflow, steps: candidates)

    expect(roomy).to have_attributes(steps: candidates, reason: "capacity_available")
    expect(partial.steps).to eq(candidates.first(2))
    expect(contended).to have_attributes(steps: [], reason: "waiting_for_fair_turn")
  end

  it "bounds runnable fanout work and reaches collect as completions release slots" do
    workflow.update_columns(state: "running")
    fanout = workflow.steps.create!(kind: "grader_fanout", position: 90, state: "succeeded", finished_at: Time.current)
    steps = grader_steps(6)
    collect = workflow.steps.create!(kind: "grader_collect", position: 106)
    fanout.update!(next_step: steps.first)
    steps.each { |grader| grader.update!(next_step: collect, depends_on_ids: [ fanout.id ]) }
    collect.update!(depends_on_ids: steps.map(&:id))
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(2)

    StepDispatcher.advance_from(fanout, check_phase_admission: false)

    expect(steps.sum { |grader| grader.reload.runs.active.count }).to eq(2)
    expect(workflow.reload.artifact("grader_fanout_admission")).to include(
      "ready_count" => 6,
      "released_count" => 2,
      "capacity" => 2
    )
    expect(enqueued_jobs.count { |entry| entry[:job] == WorkflowPhaseAdmissionJob }).to eq(1)

    steps.each do |grader|
      run = grader.reload.runs.active.last
      next unless run

      run.update_columns(state: "succeeded", finished_at: Time.current)
      grader.update_columns(state: "succeeded", finished_at: Time.current)
      StepDispatcher.advance_from(grader, check_phase_admission: false)
    end
    # The first wave released the second; complete successive waves in the
    # same deterministic order until the fan-in barrier is satisfied.
    until steps.all? { |grader| grader.reload.terminal? }
      grader = steps.find { |candidate| candidate.reload.runs.active.exists? }
      run = grader.runs.active.last
      run.update_columns(state: "succeeded", finished_at: Time.current)
      grader.update_columns(state: "succeeded", finished_at: Time.current)
      StepDispatcher.advance_from(grader, check_phase_admission: false)
    end

    expect(collect.reload.runs.count).to eq(1)
    expect(steps.map { |grader| grader.runs.count }).to all(eq(1))
  end

  it "rechecks a saturated fanout through admission instead of bypassing the bound" do
    workflow.update_columns(state: "running")
    fanout = workflow.steps.create!(kind: "grader_fanout", position: 90, state: "succeeded", finished_at: Time.current)
    steps = grader_steps(3)
    fanout.update!(next_step: steps.first)
    steps.each { |grader| grader.update!(depends_on_ids: [ fanout.id ]) }
    existing = steps.first.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "queued")
    allow_any_instance_of(described_class).to receive(:healthy_worker_capacity).and_return(1)

    expect(StepDispatcher.distributed_parallel_grader_candidate?(workflow, steps.second)).to be(true)

    StepDispatcher.resume_deferred_phase(workflow.id, steps.second.id, check_phase_admission: false)

    expect(existing.reload).to be_queued
    expect(steps.sum { |grader| grader.reload.runs.count }).to eq(1)
    expect(workflow.reload.artifact("grader_fanout_admission")).to include(
      "reason" => "grader_capacity_saturated",
      "released_count" => 0
    )
  end
end
