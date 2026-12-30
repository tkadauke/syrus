require "rails_helper"

RSpec.describe CognitumMemory::Client do
  def fixture(name) = Rails.root.join("plugins/cognitum_memory/spec/fixtures/mcp/#{name}.json").read

  before do
    responses = [
      { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1", "Content-Type" => "application/json" } },
      { status: 202, body: "" },
      { status: 200, body: fixture("assist_match"), headers: { "Content-Type" => "application/json" } }
    ]
    @requests = []
    stub_request(:post, described_class::ENDPOINT.to_s)
      .with(headers: { "Authorization" => "Bearer secret-key" })
      .to_return do |request|
        @requests << { body: JSON.parse(request.body), session_id: request.headers["Mcp-Session-Id"] }
        responses.shift
      end
  end

  it "completes the authenticated MCP initialization lifecycle before calling the tool" do
    result = described_class.new(token: "secret-key").assist(intent: "fix the regression")

    expect(result.dig("skills", 0, "summary")).to include("focused regression")
    expect(@requests.map { |request| request.dig(:body, "method") })
      .to eq([ "initialize", "notifications/initialized", "tools/call" ])
    expect(@requests.second).to include(session_id: "session-1", body: include("params" => {}))
    expect(@requests.second.fetch(:body)).not_to have_key("id")
    expect(@requests.third).to include(session_id: "session-1",
      body: include("params" => include("name" => "cognition_assist")))
  end

  it "writes approved content with cognition_remember and reports a verified save" do
    responses = [
      { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
      { status: 202, body: "" },
      { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2,
        result: { structuredContent: { saved: true, message: "stored" } }) }
    ]
    requests = []
    stub_request(:post, described_class::ENDPOINT.to_s).to_return do |request|
      requests << JSON.parse(request.body)
      responses.shift
    end

    result = described_class.new(token: "secret-key").remember(text: "I have six dogs", project_key: "pets")

    expect(result).to eq("status" => "saved", "message" => "stored")
    expect(requests.last.dig("params", "name")).to eq("cognition_remember")
    expect(requests.last.dig("params", "arguments")).to eq("text" => "I have six dogs", "project_key" => "pets")
  end

  it "preserves an upstream confirmation requirement instead of claiming a save" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(
      { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
      { status: 202, body: "" },
      { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2,
        result: { content: [ { type: "text", text: JSON.generate(requires_confirmation: true, message: "Approve this draft") } ] }) }
    )

    expect(described_class.new(token: "secret-key").remember(text: "remember me"))
      .to include("status" => "pending_confirmation")
  end

  # Regression: the outcome used to be guessed from the message when no
  # structured status was present, so wording decided whether a write counted
  # as saved, drafted or rejected. Only structured fields decide it now.
  [
    "Memory saved.",
    "Saved as draft pending approval",
    "The memory could not be saved.",
    "Nothing was created."
  ].each do |text|
    it "reports unknown, not a text-derived outcome, for the unstructured message #{text.inspect}" do
      stub_request(:post, described_class::ENDPOINT.to_s).to_return(
        { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
        { status: 202, body: "" },
        { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2,
          result: { content: [ { type: "text", text: text } ] }) }
      )

      expect(described_class.new(token: "secret-key").remember(text: "remember me").fetch("status")).to eq("unknown")
    end
  end

  it "maps an RPC error by code only, ignoring auth or rate-limit wording in the message" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(
      { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
      { status: 202, body: "" },
      { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2,
        error: { code: -32602, message: "unauthorized rate limit timeout" }) }
    )

    expect { described_class.new(token: "secret-key").remember(text: "remember me") }
      .to raise_error(described_class::ToolError)
  end

  it "does not read a tool error's wording as a confirmation or rejection" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(
      { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
      { status: 202, body: "" },
      { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2,
        result: { isError: true, content: [ { type: "text", text: "needs approval, rejected" } ] }) }
    )

    expect { described_class.new(token: "secret-key").remember(text: "remember me") }
      .to raise_error(described_class::ToolError) { |error| expect(error.message).not_to include("needs approval, rejected") }
  end

  it "maps JSON-RPC authorization errors without returning sensitive upstream data" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(
      { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
      { status: 202, body: "" },
      { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2,
        error: { code: 403, message: "revoked secret account details" }) }
    )

    expect { described_class.new(token: "secret-key").remember(text: "remember me") }
      .to raise_error(described_class::AuthenticationError) { |error| expect(error.message).not_to include("revoked secret account details") }
  end

  it "rejects oversized remember content arrays" do
    content = Array.new(described_class::MAX_CONTENT_ITEMS + 1) { { type: "text", text: "x" } }
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(
      { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
      { status: 202, body: "" },
      { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2, result: { content: }) }
    )

    expect { described_class.new(token: "secret-key").remember(text: "remember me") }
      .to raise_error(described_class::MalformedResult)
  end

  it "preserves Cognitum's explicit no-match response" do
    stub_request(:post, described_class::ENDPOINT.to_s)
      .to_return(
        { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
        { status: 202, body: "" },
        { status: 200, body: fixture("assist_no_match") }
      )

    expect(described_class.new(token: "secret-key").assist(intent: "unrelated work"))
      .to include("skills" => [])
  end

  it "maps revoked authorization without exposing response content" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(status: 401, body: "secret remote response")

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::AuthenticationError) { |error| expect(error.message).not_to include("secret remote response") }
  end

  it "maps rate limiting to a bounded error" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(status: 429, body: "slow down")

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::RateLimited) { |error| expect(error.message).not_to include("slow down") }
  end

  it "maps transport timeouts to a bounded error" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_timeout

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::Unavailable)
  end

  it "rejects malformed MCP results" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(status: 200, body: "not-json")

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::MalformedResult)
  end

  it "rejects an oversized response from its declared content length" do
    stub_request(:post, described_class::ENDPOINT.to_s).with { |request| JSON.parse(request.body)["method"] == "initialize" }.to_return(
      status: 200,
      headers: { "Content-Length" => (described_class::MAX_RESPONSE_BYTES + 1).to_s },
      body: fixture("initialize")
    )

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::MalformedResult)
    expect(@requests).to be_empty
  end

  it "stops streaming an oversized SSE response" do
    oversized = "data: #{JSON.parse(fixture("initialize")).to_json}#{" " * described_class::MAX_RESPONSE_BYTES}\n\n"
    stub_request(:post, described_class::ENDPOINT.to_s).with { |request| JSON.parse(request.body)["method"] == "initialize" }.to_return(
      status: 200, headers: { "Content-Type" => "text/event-stream" }, body: oversized
    )

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::MalformedResult)
    expect(@requests).to be_empty
  end
end
