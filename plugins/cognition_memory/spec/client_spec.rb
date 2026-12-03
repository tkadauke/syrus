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
