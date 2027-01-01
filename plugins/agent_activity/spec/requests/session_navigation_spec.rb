require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Agent session navigation", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:provider_id) { "agent_activity.sessions" }
  let(:owner_id) { provider_id }
  let(:query) { "SESSION-#{agent.id}" }
  let(:target_id) { "entity:agent_activity.session:#{agent.id}" }
  let(:canonical_url) { "/agent_activity/sessions/#{agent.id}" }
  let(:chat) { ChatSession.create!(user:, repository: Factories.repository(user:), mode: "coding") }
  let(:agent) do
    Agent.find_or_create_for!(chat).tap do |record|
      SpawnedProcess.create!(agent: record, chat_session: chat, kind: "agent", command: "private command",
        hostname: "spec-host", started_at: 1.hour.ago, finished_at: 30.minutes.ago, outcome: "succeeded")
    end
  end

  def dispatch(actor = user, **params)
    Navigation::Dispatch.new(Navigation::Catalog.new(actor), params)
  end

  it_behaves_like "a saved navigation destination", "agent_activity"
  it_behaves_like "a navigation provider" do
    before do
      # Create the repository and session before the catalog snapshots access
      # and the dispatch clock starts.
      agent
      stub_const("Navigation::Catalog::METADATA_BUDGET", 30.0)
      stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
    end
  end

  it "matches only explicit identifiers in All and presents localized metadata" do
    I18n.with_locale(:de) do
      expect(dispatch.search(provider_id, query)[:targets].first).not_to have_key(:excerpt)
      expect(dispatch.search(provider_id, "agent #{agent.id}")[:targets]).to contain_exactly(
        include(id: target_id, category: "all", title: "Agentensitzung #{agent.id}",
          breadcrumbs: [ "Agentenaktivität" ], matchKind: "exact"))
    end
    [ agent.id.to_s, "session", "session-#{agent.id}extra", "private command" ].each do |input|
      expect(dispatch.search(provider_id, input)[:targets]).to be_empty
    end
    expect(dispatch(category: "chats").search(provider_id, query)[:targets]).to be_empty
  end

  it "opens the exact finished session independently of running filters and pagination" do
    sign_in_as(user)
    get "/api/v1/app#{canonical_url}", params: { page: 99 }
    expect(response.parsed_body).to include("id" => agent.id, "chat_path" => "/chats/#{chat.id}")
    get "/api/v1/app#{canonical_url}extra"
    expect(response).to have_http_status(:not_found)
  end

  it "rechecks ownership on search, resolution and direct reads, even for admins viewing chats" do
    expect(dispatch.resolve([ target_id ])[:targets]).to be_present
    chat.update!(user: Factories.user)
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
    expect(dispatch.search(provider_id, query)[:targets]).to be_empty
    expect(dispatch(admin, page: "/admin/agent_activity").search(provider_id, query)[:targets]).to be_empty
    sign_in_as(user)
    get "/api/v1/app#{canonical_url}"
    expect(response).to have_http_status(:not_found)
  end

  it "keeps admin identities separate and checks admin rights even for a forged page hint" do
    admin_id = "entity:agent_activity.admin_session:#{agent.id}"
    expect(dispatch(page: "/admin/agent_activity").resolve([ admin_id ])[:targets]).to be_empty
    expect(dispatch(page: "/admin/agent_activity").search(provider_id, query)[:targets]).to contain_exactly(include(url: canonical_url))
    sign_in_as(user)
    get "/api/v1/app/admin#{canonical_url}"
    expect(response).to have_http_status(:forbidden)
  end

  it "resolves mixed scopes in a bounded batch and preserves the admin transcript endpoint" do
    job = Factories.job_with_run(user: admin, step_attrs: { kind: "implement" })
    run = job.runs.first
    record = Agent.find_or_create_for!(run)
    SpawnedProcess.create!(agent: record, run:, workflow: run.workflow, kind: "agent", command: "private",
      hostname: "spec-host", started_at: Time.current)
    url = "/admin/agent_activity/sessions/#{record.id}"
    id = "entity:agent_activity.admin_session:#{record.id}"
    expect(dispatch(admin, page: "/app-shell/admin/agent_activity").search(provider_id, "session#{record.id}")[:targets])
      .to contain_exactly(include(id:, url:))
    ids = [ target_id, id, "entity:agent_activity.admin_session:invalid" ]
    expect(dispatch.resolve([ "entity:agent_activity.session:#{record.id}" ])[:targets]).to be_empty
    expect(dispatch(admin).resolve(ids)[:targets]).to contain_exactly(include(id:, url:))
    expect(dispatch(admin, limit: 1).resolve(ids)[:targets]).to be_empty
    sign_in_as(admin)
    get "/api/v1/app#{url}"
    expect(response.parsed_body).to include("id" => record.id,
      "transcript_path" => "/api/v1/app/admin/agent_activity/sessions/#{run.id}/artifacts")
  end

  it "drops deleted sessions without substituting another result" do
    saved = target_id
    agent.destroy!
    expect(dispatch.resolve([ saved ])[:targets]).to be_empty
  end

  it "withdraws saved destinations when disabled or unloaded" do
    plugin = PluginRecord.find_by!(name: "agent_activity")
    expect(dispatch.resolve([ target_id ])[:targets]).to be_present
    plugin.update!(enabled: false)
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
    plugin.update!(enabled: true)
    Syrus::PluginRegistry.reset!
    expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
  end

  it "denies delegated tokens even when the issuing user owns the chat" do
    run = Factories.job_with_run(user:, run_attrs: { state: "running" }).runs.first
    token = McpInvocationContext.issue_for_app_run(run, expires_in: 5.minutes)
    get "/api/v1/app#{canonical_url}", headers: { "Authorization" => "Bearer #{token}" }
    expect(response).to have_http_status(:forbidden)
  end
end
