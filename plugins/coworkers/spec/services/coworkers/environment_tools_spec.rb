require "rails_helper"
require_relative "../../support/active_coworker_environment"

RSpec.describe Coworkers::EnvironmentTools do
  include ActiveCoworkerEnvironment

  let(:owner) { Factories.user }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Toolsmith", handle: "environment-toolsmith",
                                workspace_repo: "https://github.com/acme/widgets.git")
  end
  let!(:environment) { Coworkers::Environment.create!(coworker:, state: "draft") }
  let(:tool_context) { McpToolContext.new(surface: :chat, user: owner, agent_actor: coworker, role: AgentRole::COWORKER_CHAT) }

  before do
    Feature.create!(slug: "coworker_custom_environments", category: "Labs", name: "x", enabled: true, experimental: true)
    allow(AppSetting).to receive(:beta_mode_enabled?).and_return(true)
    allow(Syrus::Host::ToolContext).to receive(:from_server_context).and_return(tool_context)
    allow(Syrus::Host::RuntimeImages).to receive(:active_base).and_return(nil)
    allow(Syrus::Events).to receive(:publish)
  end

  it "returns the safe inspection contract" do
    response = Coworkers::EnvironmentTools::Inspect.call(server_context: {})
    payload = JSON.parse(response.content.first[:text])

    expect(payload.fetch("environment")).to include("v" => 1, "environment_id" => environment.id,
                                                     "state" => "draft", "error_code" => nil)
  end

  it "returns an actionable structured error when the live gate is disabled" do
    Feature.find_by!(slug: "coworker_custom_environments").update!(enabled: false)

    response = Coworkers::EnvironmentTools::Inspect.call(server_context: {})
    payload = JSON.parse(response.content.first[:text])

    expect(response).to be_error
    expect(payload.fetch("error")).to include(
      "code" => "feature_disabled", "retryable" => false,
      "next_action" => "Ask an administrator to enable coworker custom environments."
    )
  end

  it "requests a build and emits its durable lifecycle event" do
    revision = double(id: 41, environment_id: environment.id, environment:)
    result = double(revision:, status: { revision_id: 41, build_state: "queued" })
    request = instance_double(Coworkers::EnvironmentBuildRequest, call: result)
    workspace = instance_double(Coworkers::Workspace)
    allow(Coworkers::Workspace).to receive(:for).with({}).and_return(workspace)
    allow(Coworkers::EnvironmentBuildRequest).to receive(:new).with(coworker, workspace).and_return(request)

    response = Coworkers::EnvironmentTools::RequestBuild.call(server_context: {}, reason: "Add ffmpeg")
    payload = JSON.parse(response.content.first[:text])

    expect(request).to have_received(:call).with(created_by: owner, reason: "Add ffmpeg")
    expect(payload.fetch("request")).to include("revision_id" => 41, "build_state" => "queued")
    expect(Syrus::Events).to have_received(:publish).with(
      "coworker_environment.build_requested",
      hash_including(coworker_id: coworker.id, environment_id: environment.id, revision_id: 41)
    )
  end

  it "publishes an authorized candidate" do
    revision = Coworkers::EnvironmentRevision.create!(environment:, number: 1, state: "candidate",
      source_digest: "sha256:#{'a' * 64}")
    environment.update!(state: "candidate", candidate_revision: revision)
    authority = double(allow?: true)
    lifecycle = instance_double(Coworkers::EnvironmentLifecycle, publish!: revision)
    allow(Coworkers::EnvironmentTools::RequestPublication).to receive(:publication_risk).and_return(double)
    allow(Coworkers::EnvironmentPublicationAuthority).to receive(:new)
      .and_return(instance_double(Coworkers::EnvironmentPublicationAuthority, call: authority))
    allow(Coworkers::EnvironmentLifecycle).to receive(:new).with(environment).and_return(lifecycle)

    response = Coworkers::EnvironmentTools::RequestPublication.call(server_context: {}, reason: "Ready")
    payload = JSON.parse(response.content.first[:text])

    expect(lifecycle).to have_received(:publish!).with(revision, actor: "coworker:#{coworker.id}", authority:)
    expect(payload.fetch("published")).to be(true)
  end

  it "returns an actionable approval error when publication needs confirmation" do
    revision = Coworkers::EnvironmentRevision.create!(environment:, number: 1, state: "candidate",
      source_digest: "sha256:#{'a' * 64}")
    environment.update!(state: "candidate", candidate_revision: revision)
    authority = double(allow?: false, ask?: true)
    allow(Coworkers::EnvironmentTools::RequestPublication).to receive(:publication_risk).and_return(double)
    allow(Coworkers::EnvironmentPublicationAuthority).to receive(:new)
      .and_return(instance_double(Coworkers::EnvironmentPublicationAuthority, call: authority))

    response = Coworkers::EnvironmentTools::RequestPublication.call(server_context: {}, reason: "Ready")
    payload = JSON.parse(response.content.first[:text])

    expect(response).to be_error
    expect(payload.fetch("error")).to include(
      "code" => "approval_required", "next_action" => "Ask the owner to approve the publication request."
    )
    expect(Syrus::Events).to have_received(:publish).with(
      "coworker_environment.approval_required", hash_including(revision_id: revision.id)
    )
  end

  def rollback_target
    allow(Syrus::Host::RuntimeImages).to receive(:active_base).and_call_original
    allow(Syrus::Host::RuntimeImages).to receive(:retain)
    base = active_base
    first, current = [ 1, 2 ].map do |number|
      image = publish_environment(base)
      revision = environment.revisions.create!(number:, state: "active", runtime_image: image, base_release: base,
        source_digest: "sha256:#{Digest::SHA256.hexdigest(image.source_ref)}", runtime_abi: base.runtime_abi,
        compat_min: base.runtime_abi, compat_max: base.runtime_abi)
      activate_environment_revision(environment, revision)
    end
    expect(environment.reload.active_activation).to eq(current)
    first.revision
  end

  it "rolls back only to the revision advertised by inspection" do
    revision = rollback_target
    expect(Coworkers::EnvironmentInspection.new(environment).call.rollback_revisions).to include(revision)
    response = Coworkers::EnvironmentTools::RequestRollback.call(
      server_context: {}, revision_id: revision.id, reason: "Current image will not launch"
    )
    payload = JSON.parse(response.content.first[:text])

    expect(environment.reload.active_activation).to have_attributes(revision:, actor: "coworker:#{coworker.id}")
    expect(payload).to include("rolled_back" => true, "activation_id" => environment.active_activation_id)
  end

  it "rejects a rollback without a reason before changing the environment" do
    revision = rollback_target
    expect {
      response = Coworkers::EnvironmentTools::RequestRollback.call(
        server_context: {}, revision_id: revision.id, reason: " "
      )
      expect(response).to be_error
      expect(JSON.parse(response.content.first[:text]).dig("error", "code")).to eq("invalid_environment_transition")
    }.not_to change { environment.reload.active_activation_id }
  end
end
