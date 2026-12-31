require "rails_helper"

RSpec.describe "API: /api/v1/admin/runs/:run_id/transcript", type: :request do
  let_it_be(:admin) { Factories.user }
  let(:admin_token) { admin.generate_api_token! }
  let_it_be(:job) { Factories.job(user: admin) }
  let(:run) { job.initial_run }

  def auth = { "Authorization" => "Bearer #{admin_token}" }
  def parse_body = JSON.parse(response.body)

  def jsonl(*lines) = lines.map(&:to_json).join("\n") + "\n"

  before do
    ProviderSession.create!(
      resumable: run, provider: "codex", session_id: "abc-123",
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

  describe "GET .../transcript" do
    it "returns summary + events" do
      get "/api/v1/admin/runs/#{run.id}/transcript", headers: auth
      body = parse_body

      expect(body["run_id"]).to eq(run.id)
      expect(body["job_slug"]).to eq(job.slug)
      expect(body["session_id"]).to eq("abc-123")

      summary = body["summary"]
      expect(summary["model"]).to eq("claude-sonnet-4-6")
      expect(summary).not_to include("available_tools_at_init", "cwd", "session_id")
      expect(summary["mcp_tool_called"]).to be false  # Bash, not the MCP tool

      kinds = body["events"].map { |e| e["kind"] }
      expect(kinds).to eq(%w[ system_init tool_use result ])
    end

    it "paginates with ?page= and ?per=" do
      get "/api/v1/admin/runs/#{run.id}/transcript", params: { per: 1, page: 2 }, headers: auth
      body = parse_body
      expect(body["pagination"]["page"]).to eq(2)
      expect(body["pagination"]["per"]).to eq(1)
      expect(body["pagination"]["total_events"]).to eq(3)
      expect(body["events"].size).to eq(1)
      expect(body["events"].first["kind"]).to eq("tool_use")
    end


    it "returns 304 for an unchanged event cursor" do
      get "/api/v1/admin/runs/#{run.id}/transcript", params: { after_event: 3 }, headers: auth

      expect(response).to have_http_status(:not_modified)
    end

    it "returns one full event by index" do
      get "/api/v1/admin/runs/#{run.id}/transcript/events/1", headers: auth

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("index" => 1, "kind" => "tool_use")
    end

    it "returns JobLog fallback events when no session was captured" do
      run.provider_session.destroy
      JobLog.append!(run: run, chunk: "assistant text captured from the run log", kind: "assistant_text")

      get "/api/v1/admin/runs/#{run.id}/transcript", headers: auth

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["session_id"]).to be_nil
      expect(body["summary"]).to include("total_tool_calls" => 0, "exit_reason" => nil)
      expect(body["events"].map { |event| event["kind"] }).to eq([ "job_log" ])
      expect(body["events"].first["data"]).to include(
        "sequence" => 0,
        "kind" => "assistant_text",
        "text" => "assistant text captured from the run log"
      )
    end

    it "includes JobLog fallback events when a session transcript is incomplete" do
      run.provider_session.update!(
        transcript_jsonl: jsonl({ "type" => "assistant", "message" => { "content" => [
          { "type" => "text", "text" => "Parsed from Codex JSONL." }
        ] } })
      )
      JobLog.append!(run: run, chunk: "terminal log fallback", kind: "system")

      get "/api/v1/admin/runs/#{run.id}/transcript", headers: auth

      expect(response).to have_http_status(:ok)
      expect(parse_body["events"].map { |event| event["kind"] }).to eq([ "assistant_text", "job_log" ])
      expect(parse_body["events"].last["data"]["text"]).to eq("terminal log fallback")
    end
  end

  describe "GET .../transcript/raw" do
    it "streams the JSONL bytes" do
      get "/api/v1/admin/runs/#{run.id}/transcript/raw", headers: auth
      expect(response).to be_successful
      expect(response.content_type).to include("application/jsonl")
      expect(response.headers["Content-Disposition"]).to include("run-#{run.id}-abc-123.jsonl")
      expect(response.body).to include("system")
    end
  end
end
