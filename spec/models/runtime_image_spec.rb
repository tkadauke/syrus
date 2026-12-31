require "rails_helper"

RSpec.describe RuntimeImage do
  let_it_be(:namespace) { RuntimeImageNamespace.create!(name: "ns/a", owner_kind: "k", owner_ref: "1", provider_key: "synthetic") }
  let(:attrs) do
    { runtime_image_namespace: namespace, digest: "sha256:#{'c' * 64}", platform: "linux/amd64", source_kind: "k", source_ref: "r" }
  end

  it "defaults provenance to an empty object and availability to pending" do
    image = described_class.create!(attrs)
    expect(image.provenance).to eq({})
    expect(image).to be_pending
    expect(image.retention_state).to eq("default")
    expect(image.verification_state).to eq("unverified")
  end

  it "validates digest format and uniqueness per namespace and platform" do
    expect(described_class.new(attrs.merge(digest: "latest"))).not_to be_valid
    described_class.create!(attrs)
    expect(described_class.new(attrs)).not_to be_valid
    expect(described_class.new(attrs.merge(platform: "linux/arm64"))).to be_valid
  end

  it "only allows forward availability transitions" do
    image = described_class.create!(attrs)
    expect { image.mark_revoked!(reason: "x") }.to raise_error(RuntimeImage::InvalidTransition)
    image.mark_available!
    image.mark_revoked!(reason: "x")
    expect { image.mark_available! }.to raise_error(RuntimeImage::InvalidTransition)
    image.mark_deleted!
    expect { image.retain! }.to raise_error(RuntimeImage::InvalidTransition)
  end

  def attest(image, expires_at:, invalidated_at: nil)
    policy = { "checks" => [ { "key" => "manifest", "required" => true } ] }
    digest = RuntimeImages::Verifications::CanonicalJson.digest(policy)
    attempt = image.runtime_image_verification_attempts.create!(
      number: 1, image_digest: image.digest, state: "accepted", decision: "candidate",
      policy_snapshot: policy, policy_digest: digest, started_at: 1.hour.ago, finished_at: 1.hour.ago
    )
    attempt.create_attestation!(
      runtime_image: image, image_digest: image.digest, policy_digest: digest,
      evidence_digest: image.digest, outcome: "accepted", issued_at: 1.hour.ago,
      expires_at: expires_at, invalidated_at: invalidated_at
    )
  end

  it "only treats available, unrevoked images with a live attestation as pullable" do
    image = described_class.create!(attrs.merge(verification_state: "candidate"))
    expect(described_class.pullable).to be_empty
    image.mark_available!
    expect(image).not_to be_pullable
    attest(image, expires_at: 1.day.from_now)
    expect(image).to be_pullable
    expect(described_class.pullable).to contain_exactly(image)
  end

  it "stops treating a candidate as pullable when its attestation expires" do
    now = Time.current
    image = described_class.create!(attrs.merge(availability: "available", verification_state: "candidate"))
    attestation = attest(image, expires_at: now + 1.minute)

    expect(image.pullable?(now)).to be(true)
    expect(described_class.pullable(now)).to contain_exactly(image)
    expect(image.pullable?(now + 1.minute)).to be(false)
    expect(described_class.pullable(now + 1.minute)).to be_empty

    attestation.update!(invalidated_at: now, invalidation_reason: "policy_changed")
    expect(image.pullable?(now)).to be(false)
    expect(described_class.pullable(now)).to be_empty
  end

  it "releases retention" do
    image = described_class.create!(attrs)
    image.retain!(reason: "audit")
    expect(image.retained?).to be(true)
    image.release_retention!
    expect(image.reload.retention_state).to eq("default")
  end
end

RSpec.describe RuntimeImageNamespace do
  it "requires a well-formed unique name and an owner" do
    described_class.create!(name: "ns/a", owner_kind: "k", owner_ref: "1", provider_key: "p")
    expect(described_class.new(name: "ns/a", owner_kind: "k", owner_ref: "1", provider_key: "p")).not_to be_valid
    expect(described_class.new(name: "Bad Name", owner_kind: "k", owner_ref: "1", provider_key: "p")).not_to be_valid
    expect(described_class.new(name: "ns/b", owner_kind: "", owner_ref: "1", provider_key: "p")).not_to be_valid
  end
end
