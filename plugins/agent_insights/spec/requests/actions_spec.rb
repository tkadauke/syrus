require "rails_helper"

RSpec.describe "agent_insights actions", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:plugin) { PluginRecord.find_or_create_by!(name: "agent_insights") }

  before do
    plugin.update!(enabled: true, disableable: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    sign_in_as(user)
  end

  def rows(key = nil, **extra)
    body = { account: user.id, provider: "agent_insights.insights", route: "/", selection: [], command: key, query: "" }
    post "/api/v1/app/actions/#{key ? 'lookup' : 'discover'}", params: body.merge(extra), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "promotes the exact reviewed suggestion for an administrator" do
    job = Factories.job_with_run(user:, repository:, kind: "agent_insight", issue_number: nil)
    suggestion = AgentInsights::Suggestion.create!(job:, repository:, title: "Useful convention", category: "failure",
      severity: "high", confidence: 0.9, memory_suggestion: "Use the supported wrapper")
    sign_in_as(admin)
    target = rows("promote", account: admin.id).fetch(0)
    path = "/api/v1/app/admin/insights/#{suggestion.id}/promote_memory"
    post path, params: { action_account: admin.id, action_revision: "old" }, as: :json
    expect(response).to have_http_status(:conflict)
    post path, params: { action_account: admin.id, action_revision: target.fetch("revision") }, as: :json
    expect(response).to have_http_status(:ok)
    expect(AgentMemory::Entry.find(response.parsed_body.fetch("memory_id"))).to have_attributes(
      user_id: user.id, scope_id: repository.id, content: "Use the supported wrapper", published: true
    )
  end

  it "uses the reviewer scope and withdraws decisions on retirement" do
    expect(repository).to be_persisted
    expect(rows.pluck("key")).to include("run", "schedule")
    job = Factories.job_with_run(user:, repository:, kind: "agent_insight", issue_number: nil)
    suggestion = AgentInsights::Suggestion.create!(job:, repository:, title: "Review retries", category: "failure",
      severity: "high", confidence: 0.9, memory_suggestion: "Avoid retries")
    target = rows("review").fetch(0)
    expect(target["id"]).to eq(suggestion.id.to_s)
    expect(rows.pluck("key")).to include("preview", "discuss")
    expect(rows("promote")).to be_empty
    suggestion.update!(state: "retired", retired_reason: "Resolved")
    expect(rows(current: target).pluck("key")).not_to include("review", "preview")
    expect(rows("review")).to be_empty
  end
end
