require "support/coworker_base_release_helpers"

module ActiveCoworkerEnvironment
  include CoworkerBaseReleaseHelpers

  def activate_environment_revision(environment, revision)
    image = revision.runtime_image
    activation = environment.activations.create!(
      revision:, runtime_image: image, previous_activation: environment.active_activation,
      verification_attestation: image.runtime_image_verification_attestations.sole,
      source_digest: revision.source_digest, image_digest: image.digest,
      authority_kind: "permission", actor: "operator", activated_at: Time.current
    )
    environment.active_revision&.update!(state: "retired")
    environment.update!(state: "active", active_revision: revision,
      active_runtime_image: image, active_activation: activation)
    activation
  end
end
