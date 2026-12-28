require "rails_helper"

RSpec.describe "macOS worker drain formal conformance", :ci_only do
  self.use_transactional_tests = false

  let(:now) { Time.current.change(usec: 0) }
  let(:desired_version) { { "version" => "1.2.3", "git_sha" => "newsha" } }

  before do
    MacosWorkerDrain.delete_all
    WorkerHostHealthSample.delete_all
    InstanceVersion.delete_all
    @identity = SecureRandom.hex(6)
    @hostname = "mac-mini-#{@identity}"
    @storage_key = "storage-#{@identity}"
    allow(WorkerCapabilities).to receive(:current).and_return(
      capabilities: { "os" => [ "macos" ] }, diagnostics: {}
    )
    allow(WorkerStorageIdentity).to receive(:queue_key).and_return(@storage_key)
    allow(SyrusVersion).to receive(:hostname).and_return(@hostname)
  end

  after do
    MacosWorkerDrain.where(worker_storage_key: @storage_key).delete_all
    WorkerHostHealthSample.where(worker_storage_key: @storage_key).delete_all
    InstanceVersion.where(hostname: @hostname, role: "worker").delete_all
    # Non-transactional: the Job's owner (and with it the repository, Job and
    # Workflow) would otherwise outlive the example.
    complete_memory_offboarding!(User.find_by(id: @job_user_id)) if @job_user_id
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def build_world
    job = Factories.job
    @job_user_id = job.user_id
    run = job.initial_run
    run.workflow.update!(worker_storage_key: @storage_key, worker_hostname: @hostname)
    InstanceVersion.create!(
      hostname: @hostname, role: "worker", version: "oldsha",
      started_at: now - 10.minutes, last_heartbeat_at: now,
      capabilities: { "os" => [ "macos" ] },
      capability_diagnostics: { "xcode" => true }, desired_version: desired_version
    )
    WorkerHostHealthSample.create!(
      hostname: @hostname, worker_storage_key: @storage_key, role: "worker",
      version: "oldsha", observed_at: now, cpu_used_percent: 20,
      capabilities: { "os" => [ "macos" ] }
    )
    run
  end

  def claimant_for(run)
    RunJob.new(run.id).tap do |runner|
      runner.instance_variable_set(:@run, run)
      runner.instance_variable_set(:@step, run.step)
      runner.instance_variable_set(:@workflow, run.workflow)
      runner.instance_variable_set(:@job, run.job)
    end
  end

  it "matches the safe model when the Run claim is serialized first" do
    run = build_world
    claim_finished = Queue.new
    claim_result = nil
    rollout_result = nil

    run_concurrent_writers([
      lambda do |barrier|
        barrier.wait(:start)
        claim_result = claimant_for(run.reload).send(:acquire_run_execution!)
        claim_finished << true
      end,
      lambda do |barrier|
        barrier.wait(:start)
        claim_finished.pop
        rollout_result = MacosWorkerRollout.advance!(desired_version: desired_version, now: now)
      end
    ])

    expect(claim_result).to be(true)
    expect(run.reload).to be_running
    expect(rollout_result.state).to eq("waiting_for_active_work")
    expect(MacosWorkerDrain.find_by!(worker_storage_key: @storage_key).state).to eq("draining")
  end

  it "matches the safe model when rollout settlement is serialized first" do
    run = build_world
    rollout_finished = Queue.new
    claim_result = nil
    rollout_result = nil

    run_concurrent_writers([
      lambda do |barrier|
        barrier.wait(:start)
        rollout_result = MacosWorkerRollout.advance!(desired_version: desired_version, now: now)
        rollout_finished << true
      end,
      lambda do |barrier|
        barrier.wait(:start)
        rollout_finished.pop
        claim_result = claimant_for(run.reload).send(:acquire_run_execution!)
      end
    ])

    expect(rollout_result.state).to eq("updating")
    expect(claim_result).to be(false)
    expect(run.reload).to be_queued
    expect(MacosWorkerDrain.find_by!(worker_storage_key: @storage_key).state).to eq("updating")
  end
end
