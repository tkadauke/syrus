require "rails_helper"
require "support/synthetic_runtime_image_provider"

# Conformance for BuildPublication in formal/SyrusModel/BuildAdmission.lean.
# The model makes publication and success one atomic request-lock step. This
# spec forces the real reaper to arrive after that step has acquired the lock
# but before its publication block runs. The reaper must wait and then observe
# the succeeded attempt instead of retiring it midway through publication.
RSpec.describe "runtime image build publication model conformance", :ci_only do
  self.use_transactional_tests = false

  it "never reaps an attempt while its success block publishes" do
    provider = SyntheticRuntimeImageProvider.new(key: "publication-interleaving-#{SecureRandom.hex(4)}")
    namespace = RuntimeImageNamespace.create!(
      name: "formal/publication-#{SecureRandom.hex(4)}", owner_kind: "test", owner_ref: "publication",
      provider_key: provider.key
    )
    orchestrator = RuntimeImages::Builds::Orchestrator.new
    RuntimeImages::Builds.builder = double("builder")
    source = RuntimeImages::Builds::SourceCapture.capture(kind: "git", ref: "git://repo", revision: "f" * 40)
    request = orchestrator.submit(
      namespace: namespace, source: source, recipe: {}, platform: "linux/amd64",
      requester_kind: "test", requester_ref: "publication"
    )
    _, attempt = orchestrator.claim_next
    service = RuntimeImages::Service.new(provider: provider)
    writer_barrier = nil
    allow(service).to receive(:publish).and_wrap_original do |original, **attributes|
      writer_barrier.wait(:publication)
      original.call(**attributes)
    end
    builder = double("interleaving builder")
    allow(builder).to receive(:build) do |control:, **|
      expect(control.heartbeat).to be(true)
      RuntimeImages::Builds::Output.new(
        payload: "candidate", source_digest: source.digest, provenance: { "builder" => "formal-conformance" }
      )
    end
    accepted = lambda do |**|
      RuntimeImages::Verifications::Result.pass(evidence_references: [ { "kind" => "formal", "digest" => "test" } ])
    end
    # SQLite ignores SELECT ... FOR UPDATE. Preserve the production row-lock
    # semantics while still letting the real with_lock implementation own the
    # transaction on each connection.
    request_locks = Hash.new { |locks, id| locks[id] = Mutex.new }
    request_locks_guard = Mutex.new
    allow_any_instance_of(RuntimeImageBuildRequest).to receive(:with_lock).and_wrap_original do |original, *args, &block|
      lock = request_locks_guard.synchronize { request_locks[original.receiver.id] }
      lock.synchronize { original.call(*args, &block) }
    end
    reaped = Queue.new
    expired_at = attempt.started_at + RuntimeImages::Builds::Config.max_attempt_runtime + 1.second

    writers = [
      lambda do |barrier|
        writer_barrier = barrier
        RuntimeImages::Builds::Runner.new(
          orchestrator: RuntimeImages::Builds::Orchestrator.new, service: service, builder: builder,
          supply_chain_verifier: accepted, image_policy_verifier: accepted
        ).call(RuntimeImageBuildRequest.find(request.id), RuntimeImageBuildAttempt.find(attempt.id))
      end,
      lambda do |barrier|
        barrier.wait(:publication)
        reaped << RuntimeImages::Builds::Orchestrator.new.reap_expired(now: expired_at)
      end
    ]

    cleanup = lambda do
      RuntimeImages::Builds.builder = nil
      RuntimeImageAuditEvent.where(runtime_image_namespace_id: namespace.id).delete_all
      RuntimeImageBuildRequest.where(id: request.id).destroy_all
      RuntimeImage.where(runtime_image_namespace_id: namespace.id).destroy_all
      RuntimeImageNamespace.where(id: namespace.id).destroy_all
    end
    run_concurrent_writers(writers, timeout: 10, cleanup:) do
      expect(request.reload).to be_succeeded, -> { "attempt failed: #{attempt.reload.error_code}: #{attempt.error_message}" }
      expect(attempt.reload).to have_attributes(state: "succeeded", error_code: nil)
      expect(provider.calls.count { |name,| name == :publish }).to eq(1)
      expect(reaped.pop).to eq([ attempt ])
    end
  end
end
