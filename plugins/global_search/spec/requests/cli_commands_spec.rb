require "rails_helper"

RSpec.describe "Global Search CLI command", type: :request do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:job) { Factories.job_record(repository: repository, issue_title: "Fix deploy script", state: "running") }
  let(:chat) { ChatSession.create!(user: user, title: "General") }
  let(:message) { chat.messages.create!(role: "user", content: { "text" => "we should deploy soon" }) }

  before do
    PluginRecord.find_by!(name: "global_search").update!(enabled: true)
    sign_in_as(user)
    SyrusSearchDatabaseTasks.prepare!
  end

  def index_results
    GlobalSearch::JobIndex.upsert(job)
    ChatMessageSearchIndex.insert(message)
  end

  it "returns the former grouped text output shape" do
    index_results
    post "/api/v1/app/cli_commands/execute", params: { plugin: "global_search", path: %w[search], args: [ "deploy" ], flags: {} }, as: :json

    text = response.parsed_body.dig("result", "text")
    expect(text).to include("JOB (1)", "CHAT (1)")
    expect(text).to match(/#{job.slug}\s+running\s+Fix deploy script\s+acme\/widgets\s+Fix deploy script/)
    expect(text).to match(/##{message.id}\s+-/)
    expect(text).not_to include("<mark>")
  end

  it "returns the former raw JSON response shape for --json" do
    index_results
    post "/api/v1/app/cli_commands/execute", params: { plugin: "global_search", path: %w[search], args: [ "deploy" ], flags: { json: true } }, as: :json

    payload = JSON.parse(response.parsed_body.dig("result", "text"))
    expect(payload.fetch("filter")).to eq({})
    expect(payload.fetch("results")).to contain_exactly(
      include("type" => "job", "id" => job.id, "slug" => job.slug, "title" => job.issue_title, "state" => job.state,
              "path" => job_path(job), "repository_slug" => repository.slug),
      include("type" => "chat", "id" => message.id, "title" => chat.title, "state" => nil,
              "path" => chat_path(chat, message_id: message.id), "repository_slug" => nil)
    )
    expect(payload.fetch("results")).to all(include("snippet" => include("<mark>deploy</mark>"), "rank" => be_a(Numeric)))
  end

  it "executes the existing search sources without an internal HTTP call" do
    post "/api/v1/app/cli_commands/execute", params: {
      plugin: "global_search", path: %w[search], args: [ repository.slug ], flags: { type: "repository" }
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("result", "text")).to include("REPOSITORY (1)", repository.slug)
  end
end
