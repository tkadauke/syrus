require "rails_helper"

RSpec.describe RunHostAdmission do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "queued") }
  let(:workflow) { Workflows::Initial.instantiate(job: job, agent_provider: "codex") }
  let(:run) { workflow.first_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider) }
  let(:memory_psi) { { memory_pressure_some: 0.0 } }
  let(:concurrency_target_path) { Pathname.new(Dir.tmpdir).join("syrus-host-concurrency-spec-#{SecureRandom.hex}.json") }

  before do
    allow(HostConcurrencyTarget).to receive(:default_path).and_return(concurrency_target_path)
    HostConcurrencyTarget.reset!
    AppSetting.current.update!(workflow_admission_control_enabled: true)
    allow(SyrusVersion).to receive(:hostname).and_return("worker-a")
    allow(RunProcessParallelism).to receive(:cpu_detection).and_return(RunProcessParallelism::CpuDetection.new(count: 2, source: "cgroup"))
    allow(RunProcessParallelism).to receive(:effective_memory_limit_bytes).and_return(16.gigabytes)
    allow(RunProcessParallelism).to receive(:current_memory_bytes).and_return(2.gigabytes)
    allow(WorkerHostHealthSampler).to receive(:memory_pressure_snapshot) { memory_psi }
    workflow.update!(worker_hostname: "worker-a")
  end

  after { HostConcurrencyTarget.reset! }

  it "admits when admission control is disabled" do
    AppSetting.current.update!(workflow_admission_control_enabled: false)
    2.times { |i| compute_run_on_worker_a(i) }

    decision = described_class.call(run: run)

    expect(decision).to be_admit
    expect(decision.reason).to eq("admission_control_disabled")
    expect_reason_attribution(decision)
  end

  it "defers compute work on a critically pressured worker, even with admission control disabled" do
    AppSetting.current.update!(workflow_admission_control_enabled: false)
    worker_sample(cpu_pressure_some: 55.0, cpu_pressure_full: 6.0, worker_storage_key: "storage-critical")
    # A grader: pinned non-grader steps are not deferred for CPU alone.
    run.update!(step: Step.create!(workflow: workflow, kind: "grader", position: 50))

    decision = described_class.call(run: run)

    expect(decision).to be_defer
    expect(decision.reason).to eq("local_worker_pressure_critical")
    expect(decision.details).to include("hostname" => "worker-a", "worker_storage_key" => "storage-critical")
    expect_reason_attribution(decision)
  end

  it "does not let IO pressure alone defer a provider-bound agent turn" do
    worker_sample(io_pressure_some: 95.0, io_pressure_full: 80.0)
    workflow.update!(state: "running")
    run.update!(step: workflow.steps.find_by!(kind: "implement"))

    expect(described_class.call(run: run)).to be_admit
  end

  # Regression: graders kept a workspace's host at 100% CPU, and the agent
  # steps pinned to that workspace (test_plan, visual_review) were deferred
  # for over an hour, though they could run nowhere else.
  it "does not let CPU pressure defer an agent step pinned to its workflow's workspace" do
    worker_sample(cpu_used_percent: 100.0, cpu_pressure_some: 60.0, cpu_pressure_full: 8.0)
    workflow.update!(state: "running")
    step = workflow.steps.find_by!(kind: "implement")
    expect(step.placement_policy).to eq(Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE)
    run.update!(step: step)

    expect(described_class.call(run: run)).to be_admit
  end

  # The shape of a post-implementation review held behind a grader-pegged
  # host: admitted from the generic `runs` queue (so not on a sticky resume
  # queue), with the workflow's storage on the pressured host. Pinning comes
  # from the step needing that storage, not from the queue it arrived on.
  it "does not let CPU pressure defer a post-implementation review whose workspace lives on this host" do
    worker_sample(cpu_used_percent: 100.0, worker_storage_key: "storage-here")
    workflow.update!(state: "running", worker_storage_key: "storage-here")
    step = Step.create!(workflow: workflow, kind: "post_implementation_review", position: 60)
    expect(step).to be_agentic
    expect(step.placement_policy).to eq(Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE)
    run.update!(step: step)

    decision = described_class.call(run: run, queue_name: "runs")

    expect(decision).to be_admit
    expect(decision.details["sticky_resume_queue"]).to be(false)
  end

  it "still defers a pinned agent step for critical memory" do
    worker_sample(cpu_used_percent: 100.0, memory_used_percent: 97.0)
    workflow.update!(state: "running")
    run.update!(step: workflow.steps.find_by!(kind: "implement"))

    decision = described_class.call(run: run)

    expect(decision).to be_defer
    expect(decision.reason).to eq("local_worker_pressure_critical")
  end

  it "still defers a grader for critical CPU" do
    worker_sample(cpu_used_percent: 100.0, cpu_pressure_some: 60.0, cpu_pressure_full: 8.0)
    grader_step = Step.create!(workflow: workflow, kind: "grader", position: 50)
    run.update!(step: grader_step)

    decision = described_class.call(run: run)

    expect(decision).to be_defer
    expect(decision.reason).to eq("local_worker_pressure_critical")
  end

  it "defers guarded work while memory is actually stalling" do
    memory_psi[:memory_pressure_some] = 12.0

    decision = described_class.call(run: run)

    expect(decision).to be_defer
    expect(decision.reason).to eq("host_resource_semaphore_busy")
    expect(decision.details["resource_guard_binding_terms"]).to eq([ "memory_pressure" ])
  end

  it "defers guarded work when measured free memory is below the floor" do
    allow(RunProcessParallelism).to receive(:current_memory_bytes).and_return(15.gigabytes)

    decision = described_class.call(run: run)

    expect(decision).to be_defer
    expect(decision.details).to include("resource_guard_binding_terms" => [ "memory_headroom" ], "memory_headroom_bytes" => 1.gigabyte)
  end

  # Regression: the predicted-cost allocator charged every Run an estimated
  # memory reservation and a reserve for agent turns, and refused work on a
  # worker using a fraction of its CPU and memory.
  it "admits compute work on a healthy worker below its concurrency target regardless of what the work might cost" do
    compute_run_on_worker_a(0)

    decision = described_class.call(run: run)

    expect(decision).to be_admit
    expect(decision.reason).to eq("host_capacity_available")
  end

  it "defers compute work once the worker's concurrency target is reached" do
    2.times { |i| compute_run_on_worker_a(i) }
    pin_target!(2)

    decision = described_class.call(run: run)

    expect(decision).to be_defer
    expect(decision.details).to include(
      "resource_guard_binding_terms" => [ "concurrency_target" ],
      "active_compute_run_count" => 2,
      "concurrency_target" => 2
    )
  end

  it "raises the target and admits once a full worker has stayed healthy" do
    2.times { |i| compute_run_on_worker_a(i) }
    pin_target!(2, adjusted_at: 1.minute.ago)

    decision = described_class.call(run: run)

    expect(decision).to be_admit
  end

  # Regression: halving on CPU warnings collapsed a busy worker's target to 1
  # while it had plenty of free memory and no memory stall.
  it "keeps the target on a CPU-busy worker with healthy memory instead of halving it" do
    worker_sample(cpu_used_percent: 95.0, load_1m: 9.0, cpu_pressure_some: 40.0, cpu_pressure_full: 2.0)
    2.times { |i| compute_run_on_worker_a(i) }
    pin_target!(4, adjusted_at: 1.minute.ago)

    decision = described_class.call(run: run)

    expect(decision).to be_admit
    expect(JSON.parse(HostConcurrencyTarget.default_path.read)["target"]).to eq(4)
  end

  it "halves the target when memory is under warning pressure" do
    worker_sample(memory_used_percent: 90.0)
    pin_target!(4, adjusted_at: 1.minute.ago)

    described_class.call(run: run)

    expect(JSON.parse(HostConcurrencyTarget.default_path.read)["target"]).to eq(2)
  end

  it "neither charges nor limits provider-bound agent turns by the compute target" do
    2.times { |i| compute_run_on_worker_a(i) }
    pin_target!(2)
    workflow.update!(state: "running")
    run.update!(step: workflow.steps.find_by!(kind: "implement"))

    decision = described_class.call(run: run)

    expect(decision).to be_admit
    expect(decision.reason).to eq("provider_bound_step")
  end

  it "does not count running Runs whose worker has gone quiet" do
    2.times { |i| compute_run_on_worker_a(i, heartbeat: 1.hour.ago) }
    pin_target!(2)

    expect(described_class.call(run: run)).to be_admit
  end

  it "counts a distributed grader where its process runs" do
    elsewhere = compute_run_on_worker_a(0, workflow_host: "worker-b")
    elsewhere.spawned_processes.create!(workflow: elsewhere.workflow, kind: "grader", command: "bin/rspec", hostname: "worker-a", started_at: 1.minute.ago)
    compute_run_on_worker_a(1)
    pin_target!(2)

    decision = described_class.call(run: run)

    expect(decision).to be_defer
    expect(decision.details["active_compute_run_count"]).to eq(2)
  end

  describe "whole-host graders" do
    before do
      GraderResourceGrant.reset_inflight!
      allow(RunProcessParallelism).to receive(:host_capacity).and_return(6)
      pin_target!(12)
      run.step.update!(kind: "grader", details: { "name" => "rspec-ci-1-of-8", "resources" => { "cpu" => "all" } })
    end

    after { GraderResourceGrant.reset_inflight! }

    # Regression: eight rspec shards fanned out at once, and a 6-core worker
    # took three of them beside other whole-host graders while 12-core
    # workers each ran one. Every shard on the crowded host ran at a
    # fraction of its grant for 40+ minutes and held the merge train.
    it "refuses a third whole-host grader on a host two of them already book, with a reroutable reason" do
      2.times { |i| whole_host_grader_on_worker_a(i) }

      decision = described_class.call(run: run)

      expect(decision).to be_defer
      expect(decision.reason).to be_in(DistributedRunAdmissionRouter::REROUTABLE_REASONS)
      expect(decision.details["resource_guard_binding_terms"]).to eq([ "grader_cpu_booked" ])
    end

    it "admits a whole-host grader beside one other and books it before it spawns" do
      whole_host_grader_on_worker_a(0)

      expect(described_class.call(run: run)).to be_admit
      expect(GraderResourceGrant.inflight_claims(excluding_run_id: nil)).to eq(run.id => 3)
    end

    it "counts shards admitted moments ago that have not spawned yet" do
      2.times do |i|
        sibling = run.step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
        GraderResourceGrant.record_inflight!(sibling.id, 3)
      end

      expect(described_class.call(run: run)).to be_defer
    end

    # Regression: a pod's `runs` and `merges` pools are separate worker
    # processes, and each kept its own in-flight registry. Two whole-host
    # rspec shards were admitted three seconds apart onto one 8-CPU pod, one
    # from each process, and the pod sat at 100% CPU for half an hour.
    describe "claims recorded by another worker process on this host" do
      def claim_from_process(pid, cores)
        sibling = run.step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
        path = GraderResourceGrant.inflight_path
        state = File.exist?(path) ? JSON.parse(File.read(path)) : {}
        state[sibling.id.to_s] = { "value" => cores, "pid" => pid }
        File.write(path, JSON.generate(state))
        sibling
      end

      it "books the host out for a shard another process admitted moments ago" do
        2.times { claim_from_process(Process.ppid, 3) }

        decision = described_class.call(run: run)

        expect(decision).to be_defer
        expect(decision.details["resource_guard_binding_terms"]).to eq([ "grader_cpu_booked" ])
      end

      it "drops a claim whose recording process is gone" do
        dead_pid = Process.spawn("true")
        Process.wait(dead_pid)
        2.times { claim_from_process(dead_pid, 3) }

        expect(described_class.call(run: run)).to be_admit
        expect(GraderResourceGrant.inflight_claims(excluding_run_id: nil)).to eq(run.id => 3)
      end
    end

    # Regression: equal-work rspec shards ran `-n 12` and `-n 3` in one round
    # and took 3 and 17 minutes; the round waited for the 17.
    describe "declared cpu_min" do
      before do
        run.step.update!(details: { "name" => "rspec-ci-1-of-8", "resources" => { "cpu" => "all", "cpu_min" => 8 } })
      end

      it "reroutes a shard from a host too small to grant its minimum" do
        decision = described_class.call(run: run)

        expect(decision).to be_defer
        expect(decision.reason).to be_in(DistributedRunAdmissionRouter::REROUTABLE_REASONS)
        expect(decision.details["resource_guard_binding_terms"]).to eq([ "grader_cpu_booked" ])
      end

      it "reroutes a shard when free memory bounds its width below the minimum" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(16)
        allow(RunProcessParallelism).to receive(:current_memory_bytes).and_return(13.gigabytes)

        decision = described_class.call(run: run)

        expect(decision).to be_defer
        expect(decision.reason).to be_in(DistributedRunAdmissionRouter::REROUTABLE_REASONS)
        expect(decision.details["resource_guard_binding_terms"]).to eq([ "grader_cpu_min_unavailable" ])
      end

      it "books a second shard out of a host that can grant only one of them its minimum" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(12)
        sibling = whole_host_grader_on_worker_a(0)
        sibling.step.update!(details: sibling.step.details.merge("resources" => { "cpu" => "all", "cpu_min" => 8 }))

        expect(described_class.call(run: run).details["resource_guard_binding_terms"]).to eq([ "grader_cpu_booked" ])
      end

      it "admits a shard on a host that can grant its minimum" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(12)

        expect(described_class.call(run: run)).to be_admit
        expect(GraderResourceGrant.inflight_claims(excluding_run_id: nil)).to eq(run.id => 8)
      end

      it "starts narrow after waiting out the patience window rather than never" do
        allow(RunProcessParallelism).to receive(:host_capacity).and_return(16)
        allow(RunProcessParallelism).to receive(:current_memory_bytes).and_return(13.gigabytes)
        run.update_columns(created_at: (described_class::CPU_MIN_PATIENCE + 1.minute).ago)

        expect(described_class.call(run: run)).to be_admit
      end
    end

    it "leaves single-core bounded graders to the existing guards" do
      run.step.update!(details: { "name" => "lint", "resources" => { "cpu" => 1 } })
      2.times { |i| whole_host_grader_on_worker_a(i) }

      expect(described_class.call(run: run)).to be_admit
    end

    # Regression: two three-core E2E shards were admitted onto a six-core
    # worker an RSpec shard (cpu: all, cpu_min: 6) already booked whole. Their
    # own grant read "1 cpu of 6", the host ran at 90-99% CPU, and the shards'
    # specs timed out mid-flow while larger workers had room.
    describe "bounded graders that declared several cores" do
      before do
        run.step.update!(details: { "name" => "e2e-3-of-3", "resources" => { "cpu" => 3, "memory" => 4.gigabytes } })
      end

      it "reroutes from a host a whole-host grader already books" do
        shard = whole_host_grader_on_worker_a(0)
        shard.step.update!(details: shard.step.details.merge("resources" => { "cpu" => "all", "cpu_min" => 6 }))

        decision = described_class.call(run: run)

        expect(decision).to be_defer
        expect(decision.reason).to be_in(DistributedRunAdmissionRouter::REROUTABLE_REASONS)
        expect(decision.details["resource_guard_binding_terms"]).to eq([ "grader_cpu_booked" ])
      end

      it "reroutes when bounded claims already leave fewer cores than it declared" do
        2.times do |i|
          peer = whole_host_grader_on_worker_a(i)
          peer.step.update!(details: peer.step.details.merge("name" => "e2e-#{i + 1}-of-3", "resources" => { "cpu" => 3 }))
        end

        expect(described_class.call(run: run).details["resource_guard_binding_terms"]).to eq([ "grader_cpu_booked" ])
      end

      it "admits beside a peer when the host still has the cores, and books them before it spawns" do
        peer = whole_host_grader_on_worker_a(0)
        peer.step.update!(details: peer.step.details.merge("name" => "e2e-1-of-3", "resources" => { "cpu" => 3 }))

        expect(described_class.call(run: run)).to be_admit
        expect(GraderResourceGrant.inflight_claims(excluding_run_id: nil)).to eq(run.id => 3)
      end

      it "counts a sibling admitted moments ago that has not spawned yet" do
        sibling = run.step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
        GraderResourceGrant.record_inflight!(sibling.id, 4)

        expect(described_class.call(run: run)).to be_defer
      end

      it "starts where it is after waiting out the patience window rather than never" do
        whole_host_grader_on_worker_a(0)
        whole_host_grader_on_worker_a(1)
        run.update_columns(created_at: (described_class::CPU_MIN_PATIENCE + 1.minute).ago)

        expect(described_class.call(run: run)).to be_admit
      end
    end
  end

  # Regression: a 16Gi compute pod without cgroup delegation admitted every
  # Run of a burst against the same nearly empty working set -- e2e shards
  # declaring 4GB each, RSpec shards, agent turns -- and was OOM-killed with
  # all of them in flight once they grew.
  describe "memory booking" do
    before do
      RunMemoryBooking.reset!
      GraderResourceGrant.reset_inflight!
      allow(RunProcessParallelism).to receive(:host_capacity).and_return(16)
      allow(RunProcessParallelism).to receive(:current_memory_bytes).and_return(4.gigabytes)
      allow(CgroupDelegationProbe).to receive(:capability).and_return({ "state" => "read_only" })
      pin_target!(12)
      run.step.update!(kind: "grader", details: e2e_shard_details(3))
    end

    after do
      RunMemoryBooking.reset!
      GraderResourceGrant.reset_inflight!
    end

    it "refuses a third 4GB e2e shard while two admitted shards still hold their bookings" do
      2.times { |i| RunMemoryBooking.record!(sibling_shard(i).id, 4.gigabytes) }

      decision = described_class.call(run: run)

      expect(decision).to be_defer
      expect(decision.reason).to be_in(DistributedRunAdmissionRouter::REROUTABLE_REASONS)
      expect(decision.details).to include(
        "resource_guard_binding_terms" => [ "memory_headroom" ],
        "memory_headroom_bytes" => 12.gigabytes,
        "memory_booked_bytes" => 8.gigabytes,
        "memory_available_after_booking_bytes" => 4.gigabytes,
        "candidate_memory_reservation_bytes" => 4.gigabytes,
        "candidate_memory_reservation_source" => "declared"
      )
      expect(decision.details["memory_bookings"].map { |booking| booking["origin"] }).to eq(%w[admitted admitted])
    end

    # Regression: a pod's `runs` and `merges` pools are separate worker
    # processes; with a per-process registry each admitted work against the
    # same free memory.
    it "counts memory another worker process on this host booked moments ago" do
      path = RunMemoryBooking.inflight_path
      state = 2.times.to_h { |i| [ sibling_shard(i).id.to_s, { "value" => 4.gigabytes, "pid" => Process.ppid } ] }
      File.write(path, JSON.generate(state))

      decision = described_class.call(run: run)

      expect(decision).to be_defer
      expect(decision.details["resource_guard_binding_terms"]).to eq([ "memory_headroom" ])
      expect(decision.details["memory_booked_bytes"]).to eq(8.gigabytes)
    end

    it "books running shards whose processes have not grown into their reservation yet" do
      2.times { |i| e2e_shard_running_on_worker_a(i, max_rss: 512.megabytes) }

      decision = described_class.call(run: run)

      expect(decision.details["resource_guard_binding_terms"]).to eq([ "memory_headroom" ])
      expect(decision.details["memory_booked_bytes"]).to eq(2 * (4.gigabytes - 512.megabytes))
    end

    it "books only what running shards have not been seen using, so measured memory is not counted twice" do
      2.times { |i| e2e_shard_running_on_worker_a(i, max_rss: 3.5.gigabytes) }

      expect(described_class.call(run: run)).to be_admit
    end

    it "admits a shard beside one booked peer and books its declared memory before it spawns" do
      RunMemoryBooking.record!(sibling_shard(0).id, 4.gigabytes)

      expect(described_class.call(run: run)).to be_admit
      expect(RunMemoryBooking.inflight_bookings).to include(run.id => 4.gigabytes)
    end

    it "keeps a large grader admissible on a host with nothing booked" do
      run.step.update!(details: { "name" => "big", "resources" => { "memory_bytes" => 12.gigabytes } })

      expect(described_class.call(run: run)).to be_admit
    end

    it "books an undeclared grader by the cores it is booked for" do
      run.step.update!(details: { "name" => "rspec", "resources" => { "cpu" => "all" } })

      expect(described_class.call(run: run)).to be_admit
      expect(RunMemoryBooking.inflight_bookings[run.id]).to eq(8 * GraderResourceGrant::PARALLEL_PROCESS_MEMORY_BYTES)
    end

    it "stops counting its own reservation after waiting out the patience window rather than never starting" do
      2.times { |i| RunMemoryBooking.record!(sibling_shard(i).id, 4.gigabytes) }
      run.update_columns(created_at: (described_class::MEMORY_BOOKING_PATIENCE + 1.minute).ago)

      expect(described_class.call(run: run)).to be_admit
    end

    it "still refuses a patient Run while the existing bookings alone leave less than the floor" do
      3.times { |i| RunMemoryBooking.record!(sibling_shard(i).id, 4.gigabytes) }
      run.update_columns(created_at: (described_class::MEMORY_BOOKING_PATIENCE + 1.minute).ago)

      expect(described_class.call(run: run).details["resource_guard_binding_terms"]).to eq([ "memory_headroom" ])
    end

    it "ignores bookings of Runs that have reached a terminal state, and drops them" do
      2.times do |i|
        sibling = sibling_shard(i)
        RunMemoryBooking.record!(sibling.id, 4.gigabytes)
        sibling.update_columns(state: "failed")
      end

      expect(described_class.call(run: run)).to be_admit
      expect(RunMemoryBooking.inflight_bookings.keys).to eq([ run.id ])
    end

    it "does not book running Runs whose worker has gone quiet" do
      2.times { |i| agent_run_on_worker_a(i, heartbeat: 1.hour.ago) }
      allow(RunProcessParallelism).to receive(:current_memory_bytes).and_return(10.gigabytes)

      expect(RunMemoryBooking.new(hostname: "worker-a", active_runs: described_class.occupying_runs(hostname: "worker-a")).bookings).to be_empty
      expect(described_class.call(run: run)).to be_admit
    end

    it "does not hold back work that books nothing" do
      3.times { |i| RunMemoryBooking.record!(sibling_shard(i).id, 4.gigabytes) }
      run.step.update!(kind: "auto_rebase", details: {})

      expect(RunMemoryBooking.reservation_for(run.step)).to eq(RunMemoryBooking::NO_RESERVATION)
      expect(described_class.call(run: run)).not_to have_attributes(details: hash_including("resource_guard_binding_terms" => [ "memory_headroom" ]))
    end

    describe "agent turns" do
      before do
        workflow.update!(state: "running")
        run.update!(step: workflow.steps.find_by!(kind: "implement"))
        allow(RunProcessParallelism).to receive(:current_memory_bytes).and_return(10.gigabytes)
      end

      it "books a reserve for each running agent turn and refuses one more when the reserves leave too little" do
        2.times { |i| agent_run_on_worker_a(i) }

        decision = described_class.call(run: run)

        expect(decision).to be_defer
        expect(decision.details).to include(
          "resource_guard_binding_terms" => [ "memory_headroom" ],
          "memory_booked_bytes" => 2 * RunMemoryBooking::DEFAULT_AGENT_RESERVE_BYTES,
          "candidate_memory_reservation_source" => "agent_reserve",
          "agent_memory_reserve_bytes" => RunMemoryBooking::DEFAULT_AGENT_RESERVE_BYTES,
          "cgroup_delegation_state" => "read_only"
        )
      end

      it "books the reserve of an admitted agent turn" do
        expect(described_class.call(run: run)).to have_attributes(reason: "provider_bound_step")
        expect(RunMemoryBooking.inflight_bookings).to eq(run.id => RunMemoryBooking::DEFAULT_AGENT_RESERVE_BYTES)
      end

      it "reserves less per agent turn when spawned processes run under delegated cgroups" do
        allow(CgroupDelegationProbe).to receive(:capability).and_return({ "state" => "ready" })
        2.times { |i| agent_run_on_worker_a(i) }

        expect(described_class.call(run: run)).to be_admit
        expect(RunMemoryBooking.agent_reserve_bytes).to eq(RunMemoryBooking::DEFAULT_AGENT_RESERVE_BYTES / 2)
      end

      it "takes the reserve from the worker's environment" do
        stub_const("ENV", ENV.to_h.merge(RunMemoryBooking::AGENT_RESERVE_ENV => "512MB"))
        2.times { |i| agent_run_on_worker_a(i) }

        expect(described_class.call(run: run)).to be_admit
        expect(RunMemoryBooking.agent_reserve_bytes).to eq(512.megabytes)
      end
    end

    def e2e_shard_details(index)
      { "name" => "e2e-#{index}-of-3", "resources" => { "cpu" => 3, "memory_bytes" => 4.gigabytes } }
    end

    def sibling_shard(index)
      sibling = Factories.job_record(user: user, repository: repository, state: "running", issue_number: 800 + index)
      sibling_workflow = Workflows::Initial.instantiate(job: sibling, agent_provider: "codex")
      sibling_workflow.first_step.update!(kind: "grader", details: e2e_shard_details(index))
      sibling_workflow.first_step.runs.create!(job: sibling, trigger_kind: sibling_workflow.trigger_kind, agent_provider: sibling_workflow.agent_provider)
    end

    def e2e_shard_running_on_worker_a(index, max_rss:)
      shard = compute_run_on_worker_a(30 + index, workflow_host: "worker-b")
      shard.step.update!(kind: "grader", details: e2e_shard_details(index))
      shard.spawned_processes.create!(
        workflow: shard.workflow, kind: "grader", command: "bin/test-e2e", hostname: "worker-a", started_at: 1.minute.ago,
        resource_attribution: { "max_rss_bytes" => max_rss.to_i }
      )
      shard
    end

    def agent_run_on_worker_a(index, heartbeat: Time.current)
      agent = compute_run_on_worker_a(40 + index, heartbeat: heartbeat)
      agent.update!(step: agent.workflow.steps.find_by!(kind: "implement"))
      agent
    end
  end

  def whole_host_grader_on_worker_a(index)
    other = compute_run_on_worker_a(20 + index, workflow_host: "worker-b")
    other.step.update!(kind: "grader", details: { "name" => "rspec-ci-#{index + 2}-of-8", "resources" => { "cpu" => "all" } })
    other.spawned_processes.create!(workflow: other.workflow, kind: "grader", command: "bin/rspec", hostname: "worker-a", started_at: 1.minute.ago)
    other
  end

  it "lets background work yield to landing work while the worker is under warning pressure" do
    main_grader_job = Factories.job_record(user: user, repository: repository, state: "running", issue_number: 901)
    landing = Workflows::Initial.instantiate(job: main_grader_job, agent_provider: "codex")
    landing.update!(state: "running")
    allow(WorkDefinitions).to receive(:landing_workflow_kinds).and_return([ landing.trigger_kind ])
    allow(run).to receive(:trigger_kind).and_return("main_grader")
    worker_sample(cpu_used_percent: 6.1, load_1m: 1.8, cpu_pressure_some: 67.4, cpu_pressure_full: 0.0)

    decision = described_class.call(run: run)

    expect(decision).to be_defer
    expect(decision.reason).to eq("landing_work_has_priority")
  end

  def compute_run_on_worker_a(index, heartbeat: Time.current, workflow_host: "worker-a")
    other = Factories.job_record(user: user, repository: repository, state: "running", issue_number: 700 + index)
    other_workflow = Workflows::Initial.instantiate(job: other, agent_provider: "codex")
    other_workflow.update!(state: "running", worker_hostname: workflow_host)
    other_step = other_workflow.first_step
    other_step.update!(state: "running")
    other_step.runs.create!(
      job: other, trigger_kind: other_workflow.trigger_kind, agent_provider: other_workflow.agent_provider,
      state: "running", started_at: 2.hours.ago, last_heartbeat_at: heartbeat
    )
  end

  def pin_target!(target, adjusted_at: Time.current)
    HostConcurrencyTarget.default_path.write(JSON.generate("target" => target, "adjusted_at" => adjusted_at.iso8601))
  end

  def admission_decisions_for_reason(decision, reason)
    Syrus::Metrics.counter(:syrus_admission_decisions_total).samples.to_h[{ decision: decision, reason: reason }].to_i
  end

  def expect_reason_attribution(decision)
    expect(decision.details["reason"]).to eq(decision.reason)
    expect(admission_decisions_for_reason(decision.action, decision.reason)).to be_positive
  end

  def worker_sample(**attrs)
    WorkerHostHealthSample.create!({
      hostname: "worker-a", role: "worker", version: "test", observed_at: Time.current, raw_metrics: {}
    }.merge(attrs))
  end
end
