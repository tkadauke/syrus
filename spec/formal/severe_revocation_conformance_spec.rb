require "rails_helper"
require "tmpdir"

# Interleaving conformance for SevereRevocation. Registration and severe
# revocation share the real RuntimeImage row lock, so this exercises both
# possible serial orders. The third schedule runs the real pidless reaper
# beside revocation after a failed pid write: the digest-pinned row must remain
# running and therefore remain visible to request_termination.
RSpec.describe "SevereRevocation model conformance", :ci_only do
  self.use_transactional_tests = false

  before do
    allow(SpawnedProcessSupervisor).to receive(:ensure_running)
    @original_policy = AppSetting.current.coworker_environment_policy.deep_dup
    AppSetting.current.update!(coworker_environment_policy: CoworkerEnvironmentPolicy.current.deep_merge(
      "revocation" => { "severe_running_turns" => "terminate" }
    ))
  end

  # Non-transactional: whatever this leaves behind is seen by every later spec
  # in the same worker. destroy_all, not delete_all, so an image's
  # verification attempts, checks, and attestations go with it; leaked
  # attempts made RuntimeImages::Health warn in an unrelated spec.
  after do
    SpawnedProcess.delete_all
    RuntimeImage.destroy_all
    RuntimeImageNamespace.delete_all
    AppSetting.current.update!(coworker_environment_policy: @original_policy) if @original_policy
    expect(RuntimeImageVerificationAttempt.count).to eq(0)
  end

  def image
    @image ||= begin
      namespace = RuntimeImageNamespace.create!(name: "severe-revocation", owner_kind: "test",
        owner_ref: SecureRandom.hex(4), provider_key: "test")
      attest_runtime_image(RuntimeImage.create!(runtime_image_namespace: namespace, digest: "sha256:#{'a' * 64}",
        platform: "linux/amd64", source_kind: "test", source_ref: "revocation",
        availability: "available", verification_state: "candidate", published_at: Time.current))
    end
  end

  def runner
    ProcessRunner.new(env: {}, command: [ "/bin/true" ], mounts: ProcessRunner.mounts(Dir.tmpdir),
      network: "grader", timeout: 5, kind: "agent").tap do |instance|
      instance.instance_variable_set(:@initial_resource_attribution,
        { "runtime_image_digest" => image.digest })
    end
  end

  def revoke!
    RuntimeImages::Revocation.revoke_and_request_termination!(image,
      reason: "critical integrity failure", severity: "severe")
  end

  it "kill-requests a registration that commits before revocation" do
    registered = Queue.new
    continue = Queue.new
    process = nil

    run_concurrent_writers([
      lambda do |barrier|
        barrier.wait(:start)
        process = runner.send(:register_spawned_process)
        registered << true
        continue.pop
      end,
      lambda do |barrier|
        barrier.wait(:start)
        registered.pop
        revoke!
        continue << true
      end
    ])

    expect(process.reload).to be_running
    expect(process.kill_requested_at).to be_present
  end

  it "refuses registration after revocation commits" do
    revoked = Queue.new
    error = nil

    run_concurrent_writers([
      lambda do |barrier|
        barrier.wait(:start)
        revoke!
        revoked << true
      end,
      lambda do |barrier|
        barrier.wait(:start)
        revoked.pop
        runner.send(:register_spawned_process)
      rescue RuntimeImages::NotPullable => caught
        error = caught
      end
    ])

    expect(error).to be_a(RuntimeImages::NotPullable)
    registered_processes = SpawnedProcess.where(
      "json_extract(resource_attribution, '$.runtime_image_digest') = ?", image.digest
    )
    expect(registered_processes).to be_empty
  end

  it "keeps a failed-pid registration visible while revocation and pidless reaping interleave" do
    process = SpawnedProcess.create!(kind: "agent", command: "agent", hostname: Socket.gethostname,
      started_at: 2.minutes.ago, resource_attribution: { "runtime_image_digest" => image.digest })
    failed_pid_runner = runner
    failed_pid_runner.instance_variable_set(:@spawned_process, process)
    allow(process).to receive(:update!).and_raise(ActiveRecord::StatementInvalid, "pid write failed")
    expect { failed_pid_runner.send(:update_pid!, Process.pid) }.not_to raise_error

    job = ReapOrphanedSpawnedProcessesJob.new
    run_concurrent_writers([
      ->(barrier) { barrier.wait(:start); revoke! },
      ->(barrier) { barrier.wait(:start); job.send(:reap_pidless_processes) }
    ])

    expect(process.reload).to be_running
    expect(process.pid).to be_nil
    expect(process.kill_requested_at).to be_present
  end
end
