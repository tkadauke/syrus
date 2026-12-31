require "rails_helper"
require "support/synthetic_runtime_image_provider"

# Conformance (formal/ORACLE.md): the fixture enumerates every reachable
# combination of the six facts read by RuntimeImage's pullability decision.
# `complete == accepted` is the domain invariant: only Orchestrator#finish can
# issue an accepted attestation, and it does so only after every required check
# has a passing row. The lifecycle examples below exercise that producer and
# Reevaluator#call; the fixture examples compare RuntimeImage#pullable?, the
# SQL scope, and WorkerCache#acquire admission with the model.
RSpec.describe "ImagePullability model conformance" do
  cases = FormalConformance.cases("image_pullability")

  let(:provider) { SyntheticRuntimeImageProvider.new }
  let(:namespace) do
    RuntimeImageNamespace.create!(name: "formal/image-pullability", owner_kind: "test", owner_ref: "1", provider_key: provider.key)
  end
  let(:service) { RuntimeImages::Service.new(provider: provider) }
  let(:engine_class) do
    Class.new(RuntimeImages::WorkerCache::Engine) do
      def initialize = @images = {}
      def pull(reference, timeout:, auth: nil) = @images[reference] = reference.split("@").last
      def digests(reference) = @images.key?(reference) ? [ @images[reference] ] : []
      def labels(_reference) = {}
      def size_bytes(_reference) = 100
      def remove(reference) = @images.delete(reference)
      def disk_usage = { total_bytes: 1000, free_bytes: 900 }
    end
  end

  def add_accepted_attestation(image, now:, invalidated:, unexpired:)
    policy = { "checks" => [ { "key" => "manifest", "required" => true } ] }
    digest = RuntimeImages::Verifications::CanonicalJson.digest(policy)
    attempt = image.runtime_image_verification_attempts.create!(
      number: 1, image_digest: image.digest, state: "accepted", decision: "candidate",
      policy_snapshot: policy, policy_digest: digest, started_at: now - 1.hour, finished_at: now - 1.hour
    )
    attempt.checks.create!(position: 0, verifier_key: "manifest", required: true, state: "passed",
                           evidence_references: [ { "digest" => image.digest } ], started_at: now - 1.hour, finished_at: now - 1.hour)
    attempt.create_attestation!(
      runtime_image: image, image_digest: image.digest, policy_digest: digest,
      evidence_digest: image.digest, outcome: "accepted", issued_at: now - 1.hour,
      expires_at: unexpired ? now + 1.hour : now,
      invalidated_at: invalidated ? now - 1.minute : nil
    )
  end

  it "covers every reachable pullability input" do
    expect_input_coverage(cases, flags: %w[accepted available candidate complete invalidated revoked unexpired]) do |input|
      input.fetch("accepted") == input.fetch("complete")
    end
  end

  cases.each_with_index do |example, index|
    facts = example.except("pullable")

    it "answers #{example.fetch('pullable')} for fixture case #{index}: #{facts}" do
      now = Time.current
      image = service.publish(
        namespace: namespace, source_kind: "formal", source_ref: "case-#{index}",
        platform: "linux/amd64", payload: "case-#{index}",
        verification_state: example.fetch("candidate") ? "candidate" : "unverified"
      )
      image.update!(availability: "pending") unless example.fetch("available")
      image.update_columns(revoked_at: now) if example.fetch("revoked")
      if example.fetch("accepted")
        add_accepted_attestation(image, now: now, invalidated: example.fetch("invalidated"),
                                 unexpired: example.fetch("unexpired"))
      end

      expected = example.fetch("pullable")
      expect(image.reload.pullable?(now)).to eq(expected)
      expect(RuntimeImage.pullable(now).exists?(image.id)).to eq(expected)

      cache = RuntimeImages::WorkerCache.new(
        engine: engine_class.new, service: service, hostname: "formal-worker",
        acquire_timeout: 0.2, max_bytes: 1_000_000
      )
      if expected
        expect(cache.acquire(image).reference).to eq(image.locator)
      else
        expect { cache.acquire(image) }.to raise_error(RuntimeImages::NotPullable)
      end
    end
  end

  it "makes only a complete accepted finish pullable" do
    image = service.publish(namespace: namespace, source_kind: "formal", source_ref: "finish",
                            platform: "linux/amd64", payload: "finish")
    registry = RuntimeImages::Verifications::Registry.new
    registry.register("manifest", lambda { |**|
      RuntimeImages::Verifications::Result.pass(evidence_references: [ { "digest" => image.digest } ])
    })

    attempt = RuntimeImages::Verifications::Orchestrator.new(registry: registry, service: service)
      .verify(image, policy: { "checks" => [ { "key" => "manifest", "required" => true } ] })

    expect(attempt).to be_accepted
    expect(attempt.checks).to all(have_attributes(state: "passed"))
    expect(attempt.attestation).to be_valid_at
    expect(image.reload).to be_pullable
  end

  it "clears admission before reevaluating an expired attestation" do
    now = Time.current
    image = service.publish(namespace: namespace, source_kind: "formal", source_ref: "reevaluate",
                            platform: "linux/amd64", payload: "reevaluate", verification_state: "candidate")
    attestation = add_accepted_attestation(image, now: now, invalidated: false, unexpired: false)
    orchestrator = instance_double(RuntimeImages::Verifications::Orchestrator)
    allow(orchestrator).to receive(:verify) { expect(image.reload.verification_state).to eq("unverified"); :replacement }

    result = RuntimeImages::Verifications::Reevaluator.new(orchestrator: orchestrator).call(
      attestation, policy: attestation.attempt.policy_snapshot, now: now
    )

    expect(result).to eq(:replacement)
    expect(image.reload).not_to be_pullable
  end
end
