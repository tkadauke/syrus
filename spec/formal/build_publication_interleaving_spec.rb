require "rails_helper"
require "support/synthetic_runtime_image_provider"

# Conformance for BuildPublication in formal/SyrusModel/BuildAdmission.lean.
# The model gives publication one durable owner before the external write. This
# spec simulates process death after the registry accepted the image and forces
# the real reaper through that window. Recovery must terminate the fenced
# request instead of reaping it into a retry.
RSpec.describe "runtime image build publication model conformance", :ci_only do
  self.use_transactional_tests = false

  it "prevents the reaper from overtaking publication and never retries after worker loss" do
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
    provider_entered = Queue.new
    reaper_attempting = Queue.new
    interleaving = []
    interleaving_lock = Mutex.new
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
    worker_lost = Class.new(Exception)
    interrupted = lambda do |**|
      raise worker_lost, "worker exited"
    end
    allow(provider).to receive(:publish).and_wrap_original do |original, publication_request|
      interleaving_lock.synchronize { interleaving << :provider_entered }
      provider_entered << true
      reaper_attempting.pop
      original.call(publication_request).tap do
        interleaving_lock.synchronize { interleaving << :published }
      end
    end
    # SQLite ignores SELECT ... FOR UPDATE. Preserve the production row-lock
    # semantics while still letting the real with_lock implementation own the
    # transaction on each connection.
    request_locks = Hash.new { |locks, id| locks[id] = Mutex.new }
    request_locks_guard = Mutex.new
    allow_any_instance_of(RuntimeImageBuildRequest).to receive(:with_lock).and_wrap_original do |original, *args, &block|
      lock = request_locks_guard.synchronize { request_locks[original.receiver.id] }
      lock.synchronize do
        interleaving_lock.synchronize { interleaving << :reaper_acquired } if Thread.current[:publication_reaper]
        original.call(*args, &block)
      end
    end
    reaped = Queue.new
    expired_at = attempt.started_at + RuntimeImages::Builds::Config.max_attempt_runtime + 1.second

    writers = [
      lambda do |_barrier|
        begin
          RuntimeImages::Builds::Runner.new(
            orchestrator: RuntimeImages::Builds::Orchestrator.new, service: service, builder: builder,
            supply_chain_verifier: accepted, image_policy_verifier: interrupted
          ).call(RuntimeImageBuildRequest.find(request.id), RuntimeImageBuildAttempt.find(attempt.id))
        rescue worker_lost
          # Simulates an uncatchable worker exit after the provider returned.
        end
      end,
      lambda do |_barrier|
        Thread.current[:publication_reaper] = true
        provider_entered.pop
        interleaving_lock.synchronize { interleaving << :reaper_attempting }
        reaper_attempting << true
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
    run_concurrent_writers(writers, timeout: 60, cleanup:) do
      expect(request.reload).to be_failed
      expect(attempt.reload).to have_attributes(state: "failed", error_code: "publication_outcome_unknown", retryable: false)
      expect(interleaving).to eq(%i[provider_entered reaper_attempting published reaper_acquired])
      expect(provider.calls.count { |name,| name == :publish }).to eq(1)
      expect(reaped.pop).to eq([ attempt ])
      expect(RuntimeImages::Builds::Orchestrator.new.claim_next).to be_nil
    end
  end
end
