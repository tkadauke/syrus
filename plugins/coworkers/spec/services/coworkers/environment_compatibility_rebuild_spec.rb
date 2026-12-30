require "rails_helper"

RSpec.describe Coworkers::EnvironmentCompatibilityRebuild do
  let(:owner) { Factories.user }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Builder", handle: "compat-builder",
      workspace_repo: Factories.repository(user: owner).remote_url)
  end
  let(:environment) { Coworkers::Environment.create!(coworker:, state: "active") }
  let(:namespace) do
    RuntimeImageNamespace.create!(name: "compat-rebuild", owner_kind: "coworker_environment",
      owner_ref: coworker.id.to_s, provider_key: "synthetic")
  end
  let(:image) do
    RuntimeImage.create!(runtime_image_namespace: namespace, digest: "sha256:#{'a' * 64}",
      platform: "linux/amd64", source_kind: "coworker_environment", source_ref: "active",
      availability: "available", verification_state: "candidate")
  end
  let(:base_image) do
    RuntimeImage.create!(runtime_image_namespace: namespace, digest: "sha256:#{'b' * 64}",
      platform: "linux/amd64", source_kind: RuntimeImages::CoworkerBase::SOURCE_KIND,
      source_ref: "base", availability: "available", verification_state: "candidate")
  end
  let(:replacement) do
    CoworkerBaseRelease.create!(runtime_image: base_image, platform: "linux/amd64", status: "active",
      active_key: "linux/amd64", generation: 2, runtime_abi: 3, compat_min: 2, compat_max: 4,
      promoted_at: Time.current)
  end
  let(:replacement_base) do
    RuntimeImages::BuildRequests::Base.new(id: replacement.id, digest: replacement.digest,
      runtime_abi: replacement.runtime_abi, compat_min: replacement.compat_min, compat_max: replacement.compat_max)
  end
  let(:active) do
    chat = ChatSession.create!(user: owner)
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    source = Coworkers::EnvironmentSource.new(coworker, Coworkers::Workspace.new(chat, root: @root))
    source.seed!
    source.snapshot!.revision.tap do |revision|
      revision.update!(state: "active", runtime_image: image)
      environment.update!(state: "active", active_revision: revision, active_runtime_image: image)
    end
  end

  around do |example|
    Dir.mktmpdir do |directory|
      @root = Pathname(directory)
      example.run
    end
  end

  before do
    Feature.create!(slug: "coworker_custom_environments", category: "Labs", name: "x",
      enabled: true, experimental: true)
    allow(AppSetting).to receive(:beta_mode_enabled?).and_return(true)
    environment
    active
    allow(Syrus::Host::RuntimeImages).to receive(:base_for_rebuild).and_call_original
    allow(Syrus::Host::RuntimeImages).to receive(:base_for_rebuild).with(replacement.id).and_return(replacement_base)
  end

  it "requests an unchanged-source candidate while preserving the active digest" do
    described_class.new(runtime_image_id: image.id, replacement_base_release_id: replacement.id,
      reasons: [ "support_ended" ]).call

    rebuilt = environment.revisions.order(:number).last
    expect(rebuilt).to have_attributes(state: "building", source_digest: active.source_digest,
      source_manifest: active.source_manifest)
    expect(rebuilt.base_release).to eq(replacement)
    expect(rebuilt.build_request.recipe.fetch("input_policy")).to include("base_digest" => replacement.digest,
      "reason" => "compatibility rebuild: support_ended")
    expect(environment.reload).to have_attributes(state: "building", active_revision_id: active.id,
      active_runtime_image_id: image.id)
  end

  it "deduplicates a rebuild already targeting the replacement base" do
    existing = environment.revisions.create!(number: 2, state: "draft", source_digest: active.source_digest,
      source_manifest: active.source_manifest)
    first = Coworkers::EnvironmentBuildRequest.new(coworker, nil).call_revision(existing, base: replacement_base)
    result = nil

    expect {
      result = described_class.new(runtime_image_id: image.id, replacement_base_release_id: replacement.id,
        reasons: [ "provider_upgrade" ]).call
    }.not_to change(environment.revisions, :count)
    expect(result.revision).to eq(existing)
    expect(result.build_request).to eq(first.build_request)
  end

  it "deduplicates an unchanged-source draft created by an overlapping request" do
    existing = environment.revisions.create!(number: 2, state: "draft",
      source_digest: active.source_digest, source_manifest: active.source_manifest)
    expect {
      described_class.new(runtime_image_id: image.id, replacement_base_release_id: replacement.id,
        reasons: [ "provider_contract_outdated" ]).call
    }.not_to change(environment.revisions, :count)
    expect(existing.reload).to have_attributes(state: "building", base_release: replacement)
    expect(existing.build_request.recipe.dig("input_policy", "reason")).to eq("compatibility rebuild: provider_contract_outdated")
  end
end
