require "rails_helper"

RSpec.describe "SpendingInsights::GetSpendingTool" do
  include ActiveSupport::Testing::TimeHelpers

  let_it_be(:_bootstrap_admin) { Factories.user(admin: true) }

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [
        SpendingInsights::GetSpendingTool
      ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(name, arguments = {})
    raw = server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: name, arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  def set_run_usage(run, cost, input_tokens:, output_tokens:, created_at:, finished_at: created_at)
    run.update_columns(
      cost_usd: cost,
      input_tokens: input_tokens,
      output_tokens: output_tokens,
      created_at: created_at,
      finished_at: finished_at,
      updated_at: finished_at
    )
  end

  it "returns spending scoped to the current user and respects window and repository filters" do
    travel_to Time.zone.parse("2026-06-24 12:00:00") do
      mine = Factories.job(repository: repository, issue_number: 101, issue_title: "Mine")
      older = Factories.job(repository: repository, issue_number: 102, issue_title: "Older")
      other_repo = Factories.repository(user: user, owner: "acme", name: "other")
      other_repo_job = Factories.job(repository: other_repo, issue_number: 103, issue_title: "Other repo")
      other_user_job = Factories.job(repository: Factories.repository(user: Factories.user), issue_number: 104, issue_title: "Not mine")

      set_run_usage(
        mine.initial_run,
        1.25,
        input_tokens: 100,
        output_tokens: 20,
        created_at: Time.zone.parse("2026-05-01 12:00:00"),
        finished_at: Time.zone.parse("2026-06-23 12:00:00")
      )
      set_run_usage(older.initial_run, 8.00, input_tokens: 800, output_tokens: 80, created_at: Time.zone.parse("2026-05-01 12:00:00"))
      set_run_usage(other_repo_job.initial_run, 2.50, input_tokens: 200, output_tokens: 40, created_at: Time.zone.parse("2026-06-23 12:00:00"))
      set_run_usage(other_user_job.initial_run, 9.99, input_tokens: 900, output_tokens: 90, created_at: Time.zone.parse("2026-06-23 12:00:00"))
      chat = ChatSession.create!(user: user, cumulative_cost_usd: 0.75, created_at: Time.zone.parse("2026-01-01 12:00:00"))
      ChatSpendEntry.create!(
        chat_session: chat,
        user: user,
        incurred_at: Time.zone.parse("2026-01-01 12:00:00"),
        cost_usd: 0.75,
        agent_provider: chat.effective_chat_provider
      )

      response = call_tool("get_spending", window: "7d", repository_id: repository.id)
      body = payload(response)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(body).to include(total_cost_usd: 1.25, total_input_tokens: 100, total_output_tokens: 20)
      expect(body[:top_runs]).to contain_exactly(job_id: mine.id, title: "Mine", cost_usd: 1.25)
      expect(body[:by_day].size).to eq(7)
      expect(body[:by_day].select { |point| point[:cost_usd].positive? }).to eq([
        { date: "2026-06-23", cost_usd: 1.25 }
      ])

      all_repositories_body = payload(call_tool("get_spending", window: "7d"))
      expect(all_repositories_body[:total_cost_usd]).to eq(3.75)
    end
  end

  it "returns zero spending when no runs exist" do
    travel_to Time.zone.parse("2026-06-24 12:00:00") do
      response = call_tool("get_spending")
      body = payload(response)

      expect(body[:total_cost_usd]).to eq(0.0)
      expect(body[:total_input_tokens]).to eq(0)
      expect(body[:total_output_tokens]).to eq(0)
      expect(body[:top_runs]).to eq([])
      expect(body[:by_day].size).to eq(30)
    end
  end
end
