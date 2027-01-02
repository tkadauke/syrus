require "rails_helper"

RSpec.describe "agent_memory actions", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:plugin) { PluginRecord.find_or_create_by!(name: "agent_memory") }

  before do
    plugin.update!(enabled: true, disableable: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    sign_in_as(user)
  end

  def rows(key = nil, **extra)
    body = { account: user.id, provider: "agent_memory.memories", route: "/", selection: [], command: key, query: "" }
    post "/api/v1/app/actions/#{key ? 'lookup' : 'discover'}", params: body.merge(extra), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "limits management to active owned records and consumes the exact private revision" do
    record = AgentMemory::Entry.create!(user:, kind: "project_fact", scope: "repository", scope_id: repository.id, content: "Testing")
    AgentMemory::Entry.create!(user: admin, kind: "feedback", scope: "global", content: "Other")
    expect(rows.pluck("key")).to include("new", "search", "preview", "backup", "publish")
    expect(rows("edit").pluck("id")).to eq([ record.id.to_s ])
    target = rows("publish").fetch(0)
    guard = { action_account: user.id, action_revision: target.fetch("revision") }
    post "/api/v1/app/memories/#{record.id}/publish", params: guard, as: :json
    expect(response).to have_http_status(:ok)
    expect(record.reload).to be_published
    expect(rows("publish")).to be_empty
    expect(rows("unpublish").pluck("id")).to include(record.id.to_s)
    delete "/api/v1/app/memories/#{record.id}", params: guard, as: :json
    expect(response).to have_http_status(:conflict)
    expect(record.reload.deleted_at).to be_nil
  end

  it "withdraws access after disablement" do
    expect(rows.pluck("key")).to include("search")
    plugin.update!(enabled: false)
    post "/api/v1/app/actions/discover", params: { account: user.id, provider: "agent_memory.memories", route: "/", selection: [] }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "only offers edit for scopes the editor can target" do
    AgentMemory::Entry.create!(user:, kind: "reference", scope: "instance", content: "Shared reference")
    expect(rows("edit")).to be_empty
    get "/api/v1/app/memories/metadata"
    expect(response.parsed_body.fetch("scopes")).to contain_exactly("global", "repository")
  end
end
