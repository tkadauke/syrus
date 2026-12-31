require "rails_helper"

RSpec.describe DistributedRunAdmissionRouter do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository, state: "running") }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial", state: "running") }
  let(:step) do
    Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 10,
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      details: { "name" => "rspec", "required_capabilities" => { "os" => [ "linux" ] } }
    )
  end
  let(:run) { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind) }
  let(:admission) do
    RunHostAdmission::Decision.new(
      action: "defer", reason: "local_worker_pressure_critical", delay: 30.seconds,
      details: { "hostname" => "worker-a" }
    )
  end

  before do
    Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
      feature.category = "Operations"
      feature.name = "Distributed workflow DAG"
    end.update!(enabled: true)
    repository.update!(distributed_workflow_dag_enabled: true)
    allow(RunProcessParallelism).to receive(:host_capacity).and_return(4)
    allow(RunHostAdmissionCapacity).to receive(:host_compute_capacity).and_return(2)
  end

  def worker(hostname, storage_key, eligible: true)
    {
      "hostname" => hostname,
      "worker_storage_key" => storage_key,
      "queues" => [ "runs", "resume-#{storage_key}", "worker-#{hostname}" ],
      "eligible" => eligible
    }
  end

  def sample(hostname, **attributes)
    WorkerHostHealthSample.create!({
      hostname: hostname, role: "worker", version: "test", observed_at: Time.current,
      cpu_used_percent: 5, memory_used_percent: 10, data_root_used_percent: 10,
      raw_metrics: {}
    }.merge(attributes))
  end

  def resolver_with(*workers)
    decision = RunQueueResolver::Decision.new(
      queue_name: "runs", requirements: { "os" => [ "linux" ] }, sticky_resume: false,
      blocked_reason: nil, details: { "live_workers" => workers }
    )
    allow(RunQueueResolver).to receive(:resolve).and_call_original
    allow(RunQueueResolver).to receive(:resolve).with(run: run).and_return(decision)
  end

  # SolidQueue's tables live on their own connection and are not loaded in the
  # test environment (it runs single-database), so pending_dispatch_depth's
  # real query cannot execute here. The depth is stubbed at that boundary; the
  # rescue inside the method is what covers an unreadable queue in production.
  def dispatch_depths(depths)
    allow_any_instance_of(described_class).to receive(:pending_dispatch_depth) do |_router, hostname|
      depths.fetch(hostname, 0)
    end
  end

  # RunQueueResolver compacts each live-worker payload, so a worker with no
  # recorded storage key is published without the key rather than with a nil
  # one. The helper above always supplies it, which is why `fetch` looked safe;
  # production raised KeyError out of the reroute and failed admission for
  # Runs that had a perfectly good host to move to.
  def anonymous_worker(hostname)
    worker(hostname, nil).tap { |payload| payload.delete("worker_storage_key") }
  end

  # Production hosts run one SolidQueue process per queue group, so the
  # process consuming the Run's queue never also listens on the host's
  # dispatch queue. Requiring one process to do both found no alternative,
  # ever, and a refused shard waited on the host that refused it.
  it "reroutes to a host whose eligible process and dispatch-queue process are separate" do
    resolver_with(
      { "hostname" => "worker-b", "worker_storage_key" => "storage-b", "queues" => %w[merges merges-linux-amd64], "eligible" => true },
      { "hostname" => "worker-b", "worker_storage_key" => "storage-b", "queues" => [ "worker-worker-b" ], "eligible" => false },
      { "hostname" => "worker-b", "worker_storage_key" => "storage-b", "queues" => [ "resume-storage-b" ], "eligible" => false }
    )
    sample("worker-b")
    dispatch_depths({})

    decision = described_class.call(run: run, admission: admission)

    expect(decision).to be_reroute
    expect(decision.queue_name).to eq("worker-worker-b")
  end

  it "reroutes to a worker that has not reported a storage key" do
    resolver_with(anonymous_worker("worker-b"))
    sample("worker-b")
    dispatch_depths("worker-b" => 0)

    decision = described_class.call(run: run, admission: admission)

    expect(decision).to be_reroute
    expect(decision.queue_name).to eq("worker-worker-b")
    expect(decision.details["routed_worker"]).to eq("worker-b")
    expect(decision.details["routed_worker_storage_key"]).to be_nil
  end

  # Hostname names the dispatch queue, so a payload without one cannot be
  # routed to at all. Skipping it keeps the decision from raising midway.
  it "ignores a live worker with no hostname" do
    nameless = worker("worker-b", "storage-b").tap { |payload| payload.delete("hostname") }
    resolver_with(nameless)

    decision = described_class.call(run: run, admission: admission)

    expect(decision).not_to be_reroute
    expect(decision.details["healthy_alternatives_considered"]).to be_empty
  end

  # First-fit `find` meant every refusal in a burst picked whichever eligible
  # host the live-worker list named first.
  it "routes to the least loaded worker rather than the first one listed" do
    resolver_with(worker("worker-b", "storage-b"), worker("worker-c", "storage-c"))
    sample("worker-b")
    sample("worker-c")
    dispatch_depths("worker-b" => 3, "worker-c" => 0)

    decision = described_class.call(run: run, admission: admission)

    expect(decision).to be_reroute
    expect(decision.queue_name).to eq("worker-worker-c")
    expect(decision.details["routed_worker"]).to eq("worker-c")
  end

  # A Run on a `worker-<hostname>` queue can only ever be claimed by that
  # host, so routing past its capacity traps the work there. Counting only
  # *running* runs is what let 53 Runs stack behind one host's three threads
  # while three other hosts sat idle.
  it "counts work already queued on a host against its headroom" do
    resolver_with(worker("worker-b", "storage-b"))
    sample("worker-b")
    dispatch_depths("worker-b" => 4)

    decision = described_class.call(run: run, admission: admission)

    expect(decision).not_to be_reroute
    expect(decision.details["routing_decision"]).to eq("all_eligible_workers_pressured")
    expect(decision.details["healthy_alternatives_considered"].first)
      .to include("pending_dispatch_depth" => 4, "committed_load" => 4, "healthy_headroom" => false)
  end

  # Regression: headroom was judged against the CPU count of the worker that
  # refused the Run, not the candidate's own, so a small host judged a large
  # one full and a large host stacked a burst onto a small one.
  it "judges a candidate's headroom by the candidate's own published CPU count" do
    big = worker("worker-b", "storage-b").merge(
      "capability_diagnostics" => { "admission_capacity" => { "host_compute_capacity" => 16 } }
    )
    small = worker("worker-c", "storage-c").merge(
      "capability_diagnostics" => { "admission_capacity" => { "host_compute_capacity" => 1 } }
    )
    resolver_with(big, small)
    sample("worker-b")
    sample("worker-c")
    dispatch_depths("worker-b" => 6, "worker-c" => 2)

    decision = described_class.call(run: run, admission: admission)

    expect(decision).to be_reroute
    expect(decision.details["routed_worker"]).to eq("worker-b")
    considered = decision.details["healthy_alternatives_considered"].index_by { |entry| entry["hostname"] }
    expect(considered.fetch("worker-b")).to include("host_compute_capacity" => 16, "healthy_headroom" => true)
    expect(considered.fetch("worker-c")).to include("host_compute_capacity" => 1, "healthy_headroom" => false)
  end

  # Falling through to defer is not a dead end: RunJob#defer_run re-enqueues
  # through RunQueueResolver, which puts a placement-agnostic Run back on the
  # shared capability queue where any host with room can claim it.
  it "defers with a delay when every eligible host is at its committed capacity" do
    resolver_with(worker("worker-b", "storage-b"), worker("worker-c", "storage-c"))
    sample("worker-b")
    sample("worker-c")
    dispatch_depths("worker-b" => 4, "worker-c" => 9)

    decision = described_class.call(run: run, admission: admission)

    expect(decision).not_to be_reroute
    expect(decision.queue_name).to be_nil
    expect(decision.delay).to be_present
  end

  it "routes promptly to a healthy compatible worker and excludes the rejecting host" do
    resolver_with(worker("worker-a", "storage-a"), worker("worker-b", "storage-b"))
    sample("worker-a", cpu_pressure_some: 55, cpu_pressure_full: 6)
    sample("worker-b")

    decision = described_class.call(run: run, admission: admission)

    expect(decision).to be_reroute
    expect(decision.queue_name).to eq("worker-worker-b")
    expect(decision.delay).to be_nil
    expect(decision.details).to include(
      "rejecting_worker" => "worker-a",
      "routed_worker" => "worker-b",
      "routing_decision" => "healthy_alternative"
    )
  end

  it "uses a hostname-specific queue when eligible workers share storage" do
    resolver_with(worker("worker-a", "shared"), worker("worker-b", "shared"))
    sample("worker-a", cpu_pressure_some: 55, cpu_pressure_full: 6)
    sample("worker-b")

    decision = described_class.call(run: run, admission: admission)

    expect(decision).to be_reroute
    expect(decision.queue_name).to eq("worker-worker-b")
    expect(decision.queue_name).not_to eq("resume-shared")
  end

  it "does not claim a targeted reroute when an alternative lacks its worker queue" do
    alternative = worker("worker-b", "shared")
    alternative["queues"] = %w[runs resume-shared]
    resolver_with(worker("worker-a", "shared"), alternative)
    sample("worker-a", cpu_pressure_some: 55, cpu_pressure_full: 6)
    sample("worker-b")

    decision = described_class.call(run: run, admission: admission)

    expect(decision).not_to be_reroute
  end

  it "filters out workers that do not satisfy the Run's capabilities" do
    resolver_with(worker("worker-a", "storage-a"), worker("worker-b", "storage-b", eligible: false))
    sample("worker-a", cpu_pressure_some: 55, cpu_pressure_full: 6)
    sample("worker-b")

    decision = described_class.call(run: run, admission: admission)

    expect(decision).not_to be_reroute
    expect(decision.details.fetch("healthy_alternatives_considered").map { |entry| entry["hostname"] }).to eq([ "worker-a" ])
  end

  it "backs off and resets bounded exclusions when every eligible worker is pressured" do
    workflow.update!(artifacts: {
      "run_host_admission" => {
        "run_id" => run.id, "deferral_count" => 2, "excluded_workers" => [ "worker-b" ]
      }
    })
    resolver_with(worker("worker-a", "storage-a"), worker("worker-b", "storage-b"))
    sample("worker-a", cpu_pressure_some: 55, cpu_pressure_full: 6)
    sample("worker-b", memory_used_percent: 96)

    decision = described_class.call(run: run, admission: admission)

    expect(decision.action).to eq("defer")
    expect(decision.delay).to eq(2.minutes)
    expect(decision.details).to include(
      "routing_decision" => "all_eligible_workers_pressured",
      "excluded_workers" => [],
      "completed_exclusion_cycle" => contain_exactly("worker-a", "worker-b")
    )
  end

  # Regression: the exclusion cycle and the backoff were read only when this
  # Run had written the Workflow's admission artifact last. Parallel shards of
  # one fanout overwrite it on every refusal, so each shard found an empty
  # cycle, rerouted with no delay, and bounced between busy hosts hundreds of
  # times an hour instead of backing off.
  it "keeps its own exclusion cycle and backoff when a sibling shard wrote the artifact last" do
    sibling = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
    workflow.update!(artifacts: {
      "run_host_admission" => {
        "run_id" => sibling.id, "deferral_count" => 1, "excluded_workers" => [],
        "deferral_counts" => { run.id.to_s => 2, sibling.id.to_s => 1 },
        "excluded_workers_by_run" => { run.id.to_s => [ "worker-b" ], sibling.id.to_s => [] }
      }
    })
    resolver_with(worker("worker-a", "storage-a"), worker("worker-b", "storage-b"))
    sample("worker-a")
    sample("worker-b")

    decision = described_class.call(run: run, admission: admission)

    expect(decision).not_to be_reroute
    expect(decision.delay).to eq(2.minutes)
    expect(decision.details).to include(
      "routing_decision" => "all_eligible_workers_pressured",
      "completed_exclusion_cycle" => contain_exactly("worker-a", "worker-b")
    )
  end

  describe "grader CPU booking" do
    let(:busy_admission) do
      RunHostAdmission::Decision.new(
        action: "defer", reason: RunHostAdmission::BUSY_REASON, delay: 30.seconds,
        details: { "hostname" => "worker-a" }
      )
    end

    def sized(hostname, storage_key, cpus)
      worker(hostname, storage_key).merge(
        "capability_diagnostics" => { "admission_capacity" => { "host_compute_capacity" => cpus } }
      )
    end

    def whole_host_shard_running_on(hostname)
      shard_step = Step.create!(
        workflow: workflow, kind: "grader", position: 20,
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        details: { "name" => "rspec-1", "resources" => { "cpu" => "all", "cpu_min" => 6 } }
      )
      # Built queued and moved with update_columns: a state transition would
      # enqueue the shard through RunQueueResolver, which these examples stub
      # for the Run under test only.
      shard = shard_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
      shard.update_columns(state: "running", started_at: Time.current)
      SpawnedProcess.create!(
        run: shard, workflow: workflow, kind: "grader", command: "bundle exec rspec",
        hostname: hostname, started_at: Time.current
      )
    end

    before do
      step.update!(details: step.details.merge("resources" => { "cpu" => "all", "cpu_min" => 6 }))
    end

    # Regression: headroom counted Runs, not booked cores. An eight-CPU host
    # running one whole-host shard showed one Run and plenty of room, so the
    # refused shard was routed there and refused again, host after host.
    it "does not route a whole-host shard to a host whose cores are already booked" do
      whole_host_shard_running_on("worker-b")
      resolver_with(sized("worker-a", "storage-a", 8), sized("worker-b", "storage-b", 8), sized("worker-c", "storage-c", 16))
      sample("worker-b")
      sample("worker-c")
      dispatch_depths("worker-b" => 0, "worker-c" => 3)

      decision = described_class.call(run: run, admission: busy_admission)

      expect(decision).to be_reroute
      expect(decision.details["routed_worker"]).to eq("worker-c")
      considered = decision.details["healthy_alternatives_considered"].index_by { |entry| entry["hostname"] }
      expect(considered.fetch("worker-b")).to include("healthy_headroom" => false)
    end

    it "backs off instead of rerouting when every candidate's cores are booked" do
      whole_host_shard_running_on("worker-b")
      resolver_with(sized("worker-a", "storage-a", 8), sized("worker-b", "storage-b", 8))
      sample("worker-b")

      decision = described_class.call(run: run, admission: busy_admission)

      expect(decision).not_to be_reroute
      expect(decision.delay).to be_present
    end

    it "lets a bounded grader past its CPU patience go to a booked host" do
      step.update!(details: step.details.merge("resources" => { "cpu" => 4 }))
      run.update_columns(created_at: (RunHostAdmission::CPU_MIN_PATIENCE + 1.minute).ago)
      whole_host_shard_running_on("worker-b")
      resolver_with(sized("worker-a", "storage-a", 8), sized("worker-b", "storage-b", 8))
      sample("worker-b")

      decision = described_class.call(run: run, admission: busy_admission)

      expect(decision).to be_reroute
      expect(decision.details["routed_worker"]).to eq("worker-b")
    end
  end

  describe "committed load" do
    it "counts a distributed grader where its process runs, not on its workflow's home host" do
      workflow.update!(worker_hostname: "worker-a")
      sibling = Step.create!(
        workflow: workflow, kind: "grader", position: 11, state: "running",
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, details: { "name" => "rspec-2" }
      )
      sibling_run = sibling.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running")
      sibling_run.spawned_processes.create!(workflow: workflow, kind: "grader", command: "bin/rspec",
                                            hostname: "worker-b", started_at: 1.minute.ago)
      resolver_with(worker("worker-a", "storage-a"), worker("worker-b", "storage-b"))
      sample("worker-b")
      dispatch_depths({})

      decision = described_class.call(run: run, admission: admission)
      candidates = decision.details.fetch("healthy_alternatives_considered").index_by { |candidate| candidate.fetch("hostname") }

      expect(candidates.fetch("worker-a").fetch("active_compute_runs")).to eq(0)
      expect(candidates.fetch("worker-b").fetch("active_compute_runs")).to eq(1)
    end
  end
end
