require "rails_helper"
require "support/coworker_base_release_helpers"

RSpec.describe "Coworker custom environment conformance" do
  include CoworkerBaseReleaseHelpers

  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "conformance-maya",
      workspace_repo: repository.remote_url)
  end
  let(:environment) { Coworkers::Environment.create!(coworker:, state: "active") }
  let(:base) { active_base }

  before do
    Feature.create!(slug: "coworker_custom_environments", category: "Labs", name: "Custom environments",
      enabled: false, experimental: true)
    allow(AppSetting).to receive(:beta_mode_enabled?).and_return(true)
    allow(Syrus::Host::RuntimeImages).to receive(:current_launch_contract?).and_return(true)
  end

  def feature
    Feature.find_by!(slug: "coworker_custom_environments")
  end

  def turn(label)
    chat = ChatSession.create!(user: owner, repository:)
    message = chat.messages.create!(role: "user", content: { "text" => label })
    [ chat, message ]
  end

  def attestation(image)
    attempt = image.runtime_image_verification_attempts.create!(
      number: image.runtime_image_verification_attempts.maximum(:number).to_i + 1,
      image_digest: image.digest, state: "accepted", decision: "candidate",
      policy_snapshot: {}, policy_digest: "sha256:#{'9' * 64}",
      started_at: Time.current, finished_at: Time.current
    )
    attempt.create_attestation!(runtime_image: image, image_digest: image.digest,
      policy_digest: attempt.policy_digest, evidence_digest: image.digest,
      outcome: "accepted", issued_at: Time.current, expires_at: 1.day.from_now)
  end

  def revision(number:, state:, image:, compatible: true)
    bounds = compatible ? base.runtime_abi : base.runtime_abi + 1
    environment.revisions.create!(number:, state:, source_digest: "sha256:#{number.to_s(16) * 64}",
      runtime_image: image, base_release: base, runtime_abi: bounds, compat_min: bounds, compat_max: bounds)
  end

  def activate!(candidate, previous: environment.active_activation)
    activation = environment.activations.create!(revision: candidate, runtime_image: candidate.runtime_image,
      previous_activation: previous, verification_attestation: attestation(candidate.runtime_image),
      source_digest: candidate.source_digest, image_digest: candidate.runtime_image.digest,
      authority_kind: "permission", actor: "operator", activated_at: Time.current)
    previous&.revision&.update!(state: "retired")
    candidate.update!(state: "active") unless candidate.active?
    environment.update!(state: "active", active_revision: candidate,
      active_runtime_image: candidate.runtime_image, active_activation: activation,
      candidate_revision: nil, candidate_runtime_image: nil)
    activation
  end

  def resolve_and_persist(coworker_turn)
    chat, message = coworker_turn
    resolver = Coworkers::TurnEnvironmentSelection.new(coworker:, user_message: message)
    selection = resolver.resolve
    resolver.persist!(chat_session: chat)
    selection
  end

  def resolve(coworker_turn)
    _chat, message = coworker_turn
    Coworkers::TurnEnvironmentSelection.resolve(coworker:, user_message: message)
  end

  def publication_risk(candidate)
    snapshot = Coworkers::EnvironmentPublicationRisk::Snapshot.new(
      source_digest: candidate.source_digest, base_digest: candidate.base_release.digest,
      dependency_digest: "dependencies", sbom_digest: "sbom", network_policy_digest: "network",
      policy_digest: "policy", policy_result: "passed"
    )
    Coworkers::EnvironmentPublicationRisk.call(candidate: snapshot)
  end

  it "preserves custom state through disable and re-enable without exposing a partial path" do
    custom_image = publish_environment(base, payload: "custom")
    candidate = revision(number: 1, state: "candidate", image: custom_image)
    environment.update!(state: "candidate", candidate_revision: candidate, candidate_runtime_image: custom_image)

    disabled_selection = resolve_and_persist(turn("disabled candidate"))
    expect(disabled_selection).to have_attributes(kind: "standard", image_digest: base.digest,
      feature_gate_enabled: false)
    expect(environment.reload).to have_attributes(state: "candidate", candidate_revision_id: candidate.id,
      candidate_runtime_image_id: custom_image.id, active_revision_id: nil)

    feature.update!(enabled: true)
    enabled_without_publication = resolve_and_persist(turn("enabled candidate"))
    expect(enabled_without_publication).to have_attributes(kind: "standard", image_digest: base.digest,
      feature_gate_enabled: true)

    activation = activate!(candidate)
    enabled_custom = resolve_and_persist(turn("enabled active"))
    expect(enabled_custom).to have_attributes(kind: "custom", activation_id: activation.id,
      revision_id: candidate.id, image_digest: custom_image.digest, feature_gate_enabled: true)

    feature.update!(enabled: false)
    disabled_again = resolve_and_persist(turn("disabled active"))
    expect(disabled_again).to have_attributes(kind: "standard", image_digest: base.digest,
      feature_gate_enabled: false)
    expect(environment.reload).to have_attributes(state: "active", active_revision_id: candidate.id,
      active_runtime_image_id: custom_image.id, active_activation_id: activation.id)
    expect(candidate.reload).to be_active
    expect(custom_image.reload).to be_pullable

    feature.update!(enabled: true)
    expect(resolve_and_persist(turn("re-enabled active"))).to have_attributes(
      kind: "custom", activation_id: activation.id, image_digest: custom_image.digest
    )
  end

  it "pins concurrent turns independently across an atomic publication" do
    feature.update!(enabled: true)
    first_image = publish_environment(base, payload: "first")
    first_revision = revision(number: 1, state: "active", image: first_image)
    first_activation = activate!(first_revision)
    first_turn = turn("first concurrent turn")
    second_turn = turn("second concurrent turn")

    first = resolve_and_persist(first_turn)
    replacement_image = publish_environment(base, payload: "replacement")
    replacement = revision(number: 2, state: "candidate", image: replacement_image)
    replacement_activation = activate!(replacement, previous: first_activation)
    second = resolve_and_persist(second_turn)

    expect(first).to have_attributes(activation_id: first_activation.id, image_digest: first_image.digest)
    expect(second).to have_attributes(activation_id: replacement_activation.id, image_digest: replacement_image.digest)
    expect(Coworkers::TurnEnvironmentSelection.resolve(coworker:, user_message: first_turn.last))
      .to have_attributes(activation_id: first_activation.id, image_digest: first_image.digest)
  end

  it "maps publication permission allow, ask, and deny without changing the candidate" do
    feature.update!(enabled: true)
    custom_image = publish_environment(base, payload: "permission-matrix")
    candidate = revision(number: 1, state: "candidate", image: custom_image)
    environment.update!(state: "candidate", candidate_revision: candidate, candidate_runtime_image: custom_image)
    risk = publication_risk(candidate)
    authority = -> { Coworkers::EnvironmentPublicationAuthority.new(
      owner:, coworker:, environment:, revision: candidate, risk:
    ) }
    descriptor = Coworkers::EnvironmentPermissionProvider.permission_capability_descriptors.find do |entry|
      entry.operation == Coworkers::EnvironmentPermissionProvider.operation(:publish)
    end
    management = Syrus::Host::PermissionManagement.new(owner)
    rule_payload = {
      "capability" => descriptor.capability, "operation" => descriptor.operation,
      "role" => AgentRole::COWORKER, "subject_selector_type" => "agent",
      "subject_selector_id" => coworker.id.to_s, "resource_scope" => {}
    }

    ask = authority.call.call
    expect(ask).to be_ask
    expect(ask.action).to eq(:pending_publication)

    denial = management.deny!(rule_payload, actor: owner)
    deny = authority.call.call
    expect(deny).to be_deny
    expect(deny.action).to eq(:retain_candidate)

    denial.revoke!(actor: owner)
    management.lease!(rule_payload.merge(
      "arguments" => ask.subject.permission_arguments, "duration" => "invocation", "max_uses" => 1
    ), actor: owner)
    allow_result = authority.call.call
    expect(allow_result).to be_allow
    expect(allow_result.action).to eq(:publish)
    expect(environment.reload).to have_attributes(state: "candidate", candidate_revision_id: candidate.id)
  end

  it "fails closed for incompatible and revoked active digests" do
    feature.update!(enabled: true)
    incompatible_image = publish_environment(base, payload: "incompatible")
    incompatible = revision(number: 1, state: "active", image: incompatible_image, compatible: false)
    activate!(incompatible)

    expect { resolve_and_persist(turn("incompatible")) }
      .to raise_error(Coworkers::TurnEnvironmentSelection::Unavailable, /incompatible with runtime ABI/)

    incompatible_image.mark_revoked!(reason: "scanner finding")

    expect { resolve_and_persist(turn("revoked")) }
      .to raise_error(Coworkers::TurnEnvironmentSelection::Unavailable)
    expect(environment.reload).to have_attributes(active_revision_id: incompatible.id,
      active_runtime_image_id: incompatible_image.id)
  end

  it "fails closed when the standard base cannot be resolved during a registry outage" do
    outage = RuntimeImages::BuildRequests::BaseLaunch.new(
      state: :unavailable, code: "registry_unavailable", message: "registry unavailable",
      base: nil, runtime_image: nil
    )
    allow(Syrus::Host::RuntimeImages).to receive(:base_launch).and_return(outage)

    expect { resolve(turn("registry outage")) }
      .to raise_error(Coworkers::TurnEnvironmentSelection::Unavailable, "registry unavailable")
    expect(Coworkers::TurnEnvironmentBinding).not_to exist
  end

  it "retains an unpublished candidate when its required scanner is unavailable" do
    custom_image = publish_environment(base, payload: "scanner-outage")
    candidate = revision(number: 1, state: "candidate", image: custom_image)
    environment.update!(state: "candidate", candidate_revision: candidate, candidate_runtime_image: custom_image)
    scanner = instance_double(RuntimeImages::Verifications::SupplyChainScanner)
    allow(scanner).to receive(:call).and_raise(RuntimeImages::ProviderError, "scanner offline")
    registry = RuntimeImages::Verifications::Registry.new
    registry.register("supply_chain", RuntimeImages::Verifications::SupplyChainVerifier.new(scanner:))

    attempt = RuntimeImages::Verifications::Orchestrator.new(registry:, service: base_service).verify(
      custom_image,
      policy: {
        "checks" => [ { "key" => "supply_chain", "required" => true } ],
        "vulnerabilities" => { "blocked_severities" => %w[critical high] }
      }
    )

    expect(attempt).to have_attributes(state: "blocked", failure_code: "scanner_unavailable")
    expect(environment.reload).to have_attributes(state: "candidate", candidate_revision_id: candidate.id,
      candidate_runtime_image_id: custom_image.id, active_revision_id: nil)
  end

  it "fails closed when an active custom revision's base support expires" do
    feature.update!(enabled: true)
    custom_image = publish_environment(base, payload: "expired-base")
    active_revision = revision(number: 1, state: "active", image: custom_image)
    activate!(active_revision)
    base.update!(supported_until: 1.minute.ago)

    expect { resolve(turn("expired active base")) }
      .to raise_error(Coworkers::TurnEnvironmentSelection::Unavailable,
        "the active environment base has been revoked or expired")
    expect(environment.reload).to have_attributes(active_revision_id: active_revision.id,
      active_runtime_image_id: custom_image.id)
  end

  it "rejects a pinned turn after its retained image is revoked" do
    base
    pinned_turn = turn("pinned image")
    binding = resolve_and_persist(pinned_turn)
    binding.runtime_image.retain!(reason: "turn binding")
    binding.runtime_image.mark_revoked!(reason: "security response")

    expect { resolve(pinned_turn) }
      .to raise_error(Coworkers::TurnEnvironmentSelection::Unavailable, "the pinned image has been revoked")
    expect(binding.runtime_image.reload).to be_retained
  end

  it "rejects a pinned turn after its base support expires" do
    base
    pinned_turn = turn("pinned base")
    binding = resolve_and_persist(pinned_turn)
    base.update!(supported_until: 1.minute.ago)

    expect { resolve(pinned_turn) }
      .to raise_error(Coworkers::TurnEnvironmentSelection::Unavailable,
        "the pinned base has been revoked or expired")
    expect(binding.runtime_image.reload).to be_pullable
  end
end
