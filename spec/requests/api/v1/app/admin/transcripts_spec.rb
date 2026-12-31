require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/runs/:run_id/transcript", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:non_admin) do
    admin
    Factories.user(admin: false)
  end
  let_it_be(:job) { Factories.job(user: admin) }
  let(:run) { job.initial_run }

  def parse_body
    JSON.parse(response.body)
  end

  def jsonl(*lines)
    lines.map(&:to_json).join("\n") + "\n"
  end

  before do
    ProviderSession.create!(
      resumable: run,
      provider: "codex",
      session_id: "abc-123",
      transcript_jsonl: jsonl(
        { "type" => "system", "subtype" => "init", "model" => "claude-sonnet-4-6",
          "cwd" => "/x", "tools" => [ "Bash", "mcp__syrus__submit_summary" ],
          "session_id" => "abc-123" },
        { "type" => "assistant", "message" => { "content" => [
          { "type" => "tool_use", "name" => "Bash", "input" => { "command" => "ls" }, "id" => "u1" }
        ] } },
        { "type" => "result", "subtype" => "success", "num_turns" => 1,
          "duration_ms" => 200, "total_cost_usd" => 0.01, "is_error" => false }
      )
    )
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/admin/runs/#{run.id}/transcript"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "403s with a JSON error for non-admin users" do
    sign_in_as(non_admin)

    get "/api/v1/app/admin/runs/#{run.id}/transcript"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "403s invocation tokens even when their owner is an admin", :skip_sign_in do
    chat = ChatSession.create!(user: admin)

    [
      McpInvocationContext.issue_for_app_run(run),
      McpInvocationContext.issue_for_app_chat(chat)
    ].each do |token|
      get "/api/v1/app/admin/runs/#{run.id}/transcript", headers: { "Authorization" => "Bearer #{token}" }

      expect(response).to have_http_status(:forbidden)
      expect(parse_body.dig("error", "code")).to eq("forbidden")
    end
  end

  it "returns summary and paginated events for admin users" do
    sign_in_as(admin)

    get "/api/v1/app/admin/runs/#{run.id}/transcript", params: { per: 1, page: 2 }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body).to include(
      "run_id" => run.id,
      "job_id" => job.id,
      "job_slug" => job.slug,
      "session_id" => "abc-123"
    )
    expect(body["summary"]).to include("model" => "claude-sonnet-4-6")
    expect(body["summary"]).not_to include("available_tools_at_init", "cwd", "session_id")
    expect(body["pagination"]).to include(
      "page" => 2,
      "per" => 1,
      "total_events" => 3
    )
    expect(body["events"].first["kind"]).to eq("tool_use")
  end

  it "returns JobLog fallback events when no session was captured" do
    sign_in_as(admin)
    run.provider_session.destroy
    JobLog.append!(run: run, chunk: "fallback transcript row", kind: "system")

    get "/api/v1/app/admin/runs/#{run.id}/transcript"

    expect(response).to have_http_status(:ok)
    expect(parse_body["session_id"]).to be_nil
    expect(parse_body["events"].map { |event| event["kind"] }).to eq([ "job_log" ])
    expect(parse_body["events"].first["data"]).to include(
      "kind" => "system",
      "text" => "fallback transcript row"
    )
  end


  it "returns 304 when a delta cursor already matches the event count" do
    sign_in_as(admin)

    get "/api/v1/app/admin/runs/#{run.id}/transcript", params: { after_event: 3 }

    expect(response).to have_http_status(:not_modified)
    expect(response.body).to be_empty
  end

  it "loads one full event by its stable transcript index" do
    sign_in_as(admin)

    get "/api/v1/app/admin/runs/#{run.id}/transcript/events/1"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("index" => 1, "kind" => "tool_use")
  end
end
