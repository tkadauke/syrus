module RuntimeImageVerificationHelpers
  def attest_runtime_image(image, expires_at: 1.day.from_now, invalidated_at: nil)
    policy = { "checks" => [ { "key" => "manifest", "required" => true } ] }
    digest = RuntimeImages::Verifications::CanonicalJson.digest(policy)
    attempt = image.runtime_image_verification_attempts.create!(
      number: image.runtime_image_verification_attempts.maximum(:number).to_i + 1,
      image_digest: image.digest, state: "accepted", decision: "candidate",
      policy_snapshot: policy, policy_digest: digest, started_at: 1.hour.ago, finished_at: 1.hour.ago
    )
    attempt.checks.create!(position: 0, verifier_key: "manifest", required: true, state: "passed",
                           evidence_references: [ { "digest" => image.digest } ])
    attempt.create_attestation!(runtime_image: image, image_digest: image.digest, policy_digest: digest,
                                evidence_digest: image.digest, outcome: "accepted", issued_at: 1.hour.ago,
                                expires_at: expires_at, invalidated_at: invalidated_at)
    image
  end
end

RSpec.configure { |config| config.include RuntimeImageVerificationHelpers }
