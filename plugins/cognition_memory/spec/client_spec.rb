require "rails_helper"

RSpec.describe CognitionMemory::Client do
  def fixture(name) = Rails.root.join("plugins/cognition_memory/spec/fixtures/mcp/#{name}.json").read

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

  # Regression: with no structured status, the outcome was read from the
  # message, and any message mentioning "saved" or "stored" counted as a save
  # unless it said literally "not saved"/"not stored". A failure such as
  # "could not be saved" was reported to the user as saved.
  [
    "The memory could not be saved.",
    "Memory was never stored.",
    "Unable to save: this memory wasn't stored.",
    "Nothing was created."
  ].each do |text|
    it "does not report a save for the negated message #{text.inspect}" do
      stub_request(:post, described_class::ENDPOINT.to_s).to_return(
        { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
        { status: 202, body: "" },
        { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2,
          result: { content: [ { type: "text", text: text } ] }) }
      )

      expect(described_class.new(token: "secret-key").remember(text: "remember me").fetch("status")).not_to eq("saved")
    end
  end

  it "still reads an affirmative plain-text message as a save" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(
      { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
      { status: 202, body: "" },
      { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2,
        result: { content: [ { type: "text", text: "Memory saved." } ] }) }
    )

    expect(described_class.new(token: "secret-key").remember(text: "remember me").fetch("status")).to eq("saved")
  end

  it "maps JSON-RPC authorization errors without returning sensitive upstream data" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(
      { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
      { status: 202, body: "" },
      { status: 200, body: JSON.generate(jsonrpc: "2.0", id: 2,
        error: { code: 403, message: "revoked secret account details" }) }
    )

    expect { described_class.new(token: "secret-key").remember(text: "remember me") }
      .to raise_error(described_class::AuthenticationError, "Cognition account authorization is invalid or revoked")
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

  it "preserves Cognition's explicit no-match response" do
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
      .to raise_error(described_class::AuthenticationError, "Cognition account authorization is invalid or revoked")
  end

  it "maps rate limiting to a bounded error" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(status: 429, body: "slow down")

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::RateLimited, "Cognition rate limit was reached")
  end

  it "maps transport timeouts to a bounded error" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_timeout

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::Unavailable, "Cognition is temporarily unavailable")
  end

  it "rejects malformed MCP results" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(status: 200, body: "not-json")

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::MalformedResult)
  end

  it "rejects an oversized response from its declared content length" do
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(
      status: 200,
      headers: { "Content-Length" => (described_class::MAX_RESPONSE_BYTES + 1).to_s },
      body: "{}"
    )

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::MalformedResult, "Cognition response exceeded the size limit")
  end

  it "stops streaming an oversized SSE response" do
    oversized = "data: #{"x" * described_class::MAX_RESPONSE_BYTES}\n\n"
    stub_request(:post, described_class::ENDPOINT.to_s).to_return(
      status: 200, headers: { "Content-Type" => "text/event-stream" }, body: oversized
    )

    expect { described_class.new(token: "secret-key").assist(intent: "work") }
      .to raise_error(described_class::MalformedResult, "Cognition response exceeded the size limit")
  end
end
