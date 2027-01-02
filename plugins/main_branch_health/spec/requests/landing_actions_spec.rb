require "rails_helper"

RSpec.describe "Repository landing actions", type: :request do
  let!(:bootstrap_admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user:, main_branch_health_enabled: true, landing_paused: true) }

  def choices
    post "/api/v1/app/actions/lookup", as: :json, params: {
      account: user.id, route: "/", provider: "main_branch_health.landing", selection: [], command: "resume", query: ""
    }
    response.parsed_body.fetch("rows") if response.successful?
  end

  it "only resumes a paused repository managed by the actor" do
    sign_in_as(user)
    other = Factories.repository(main_branch_health_enabled: true, landing_paused: true)
    other.repository_memberships.create!(user:, role: "write")
    repo.reload
    expect(choices.pluck("id")).to eq([ repo.id.to_s ])
    post "/api/v1/app/repositories/#{repo.id}/resume_landing", params: { account: user.id, action_revision: choices.first.fetch("revision") }, as: :json
    expect(response).to have_http_status(:ok)
    expect(repo.reload).not_to be_landing_paused
    expect(choices).to be_empty
  end

  it "withdraws the provider when disabled" do
    sign_in_as(user)
    PluginRecord.find_by!(name: "main_branch_health").update!(enabled: false)
    choices
    expect(response).to have_http_status(:conflict)
  end
end
