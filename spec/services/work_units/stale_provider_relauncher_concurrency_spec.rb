require "rails_helper"

RSpec.describe WorkUnits::StaleProviderRelauncher, "concurrent releases", :ci_only do
  self.use_transactional_tests = false

  before do
    skip "MySQL row locking is required" unless ActiveRecord::Base.connection.adapter_name == "Mysql2"

    @user = Factories.user
    @repository = Factories.repository(user: @user)
    @job = Factories.job_record(
      user: @user,
      repository: @repository,
      state: "running",
      agent_provider: "codex",
      job_provider_setting: "codex"
    )
    @workflow = WorkUnits::Launcher.instantiate(
      kind: "initial",
      job: @job,
      agent_provider: "claude",
      idempotency_key: "concurrent-provider-relaunch"
    )
    @workflow.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
  end

  after do
    @job&.destroy!
    @repository&.destroy!
    complete_memory_offboarding!(@user)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "lets concurrent releasers claim an unchanged provider decision once" do
    workflow_id = @workflow.id
    work_unit_id = @workflow.work_unit.id
    barrier = nil
    results = Queue.new

    allow(Lineage).to receive(:lock!).and_wrap_original do |method, record|
      if record.is_a?(Workflow) && record.id == workflow_id && !Thread.current[:provider_relaunch_lock_reached]
        Thread.current[:provider_relaunch_lock_reached] = true
        barrier&.wait(:before_lineage_lock)
      end
      method.call(record)
    end

    writers = 2.times.map do
      lambda do |writer_barrier|
        barrier = writer_barrier
        results << described_class.release!(WorkUnit.find(work_unit_id))
      end
    end

    run_concurrent_writers(writers, timeout: 120, barrier_timeout: 60) do
      expect(2.times.map { results.pop }).to contain_exactly(true, false)
      expect(@workflow.reload).to be_cancelled
      expect(@workflow.work_unit.work_intent.reload.payload_artifact(described_class::RELAUNCH_GUARD_ARTIFACT)).to include(
        "last_desired_provider" => "codex",
        "relaunch_count" => 1
      )
    end
  end
end
