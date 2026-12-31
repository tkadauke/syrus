require "rails_helper"

RSpec.describe "App API repository ref-movement actions", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }

  before do
    clone = RepositoryBareClone.new(repository)
    allow(RepositoryBareClone).to receive(:new).and_call_original
    allow(RepositoryBareClone).to receive(:new).with(repository).and_return(clone)
    allow(clone).to receive(:read_from_default_branch).and_call_original
    allow(clone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(<<~YAML)
      delivery:
        tracks:
          default:
            branch: develop
        promotion:
          enabled: true
          mode: manual_pr
    YAML
  end

  it "dispatches a promotion for a writable repository" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/repositories/#{repository.id}/ref_movement_actions", params: { action_name: "promote_development_to_release" }, as: :json
    }.to change(RefMovementAction, :count).by(1)

    expect(response).to have_http_status(:ok)
    action = RefMovementAction.find(JSON.parse(response.body).fetch("ref_movement_action_id"))
    expect(action).to be_dispatched
    expect(action).to have_attributes(source_ref: "develop", target_ref: "main", mode: "manual_pr")
  end

  it "returns the blocker for an in-flight promotion" do
    sign_in_as(user)
    post "/api/v1/app/repositories/#{repository.id}/ref_movement_actions", params: { action_name: "promote_development_to_release" }, as: :json
    workflow = RefMovementAction.last.workflow

    post "/api/v1/app/repositories/#{repository.id}/ref_movement_actions", params: { action_name: "promote_development_to_release" }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    blocked = RefMovementAction.last
    expect(blocked).to be_blocked
    expect(blocked.blocked_reason).to include(workflow.id.to_s, workflow.reload.state)
    expect(JSON.parse(response.body).fetch("error")).to include("code" => "validation_failed", "message" => blocked.blocked_reason)
  end

  it "rejects unsupported actions with localized copy" do
    sign_in_as(user)

    post "/api/v1/app/repositories/#{repository.id}/ref_movement_actions", params: { action_name: "unknown" }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(JSON.parse(response.body).dig("error", "message")).to eq(I18n.t("api.repository_ref_movement_actions.invalid_action"))
  end
end
