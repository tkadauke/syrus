require "rails_helper"

RSpec.describe CognitionMemory::Client do
  def fixture(name) = Rails.root.join("plugins/cognition_memory/spec/fixtures/mcp/#{name}.json").read

  before do
    stub_request(:post, described_class::ENDPOINT.to_s)
      .with(headers: { "Authorization" => "Bearer secret-key" })
      .to_return(
        { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1", "Content-Type" => "application/json" } },
        { status: 200, body: fixture("assist_match"), headers: { "Content-Type" => "application/json" } }
      )
  end

  it "uses the authenticated MCP initialize and tools/call flow" do
    result = described_class.new(token: "secret-key").assist(intent: "fix the regression")

    expect(result.dig("skills", 0, "summary")).to include("focused regression")
    expect(a_request(:post, described_class::ENDPOINT.to_s).with { |request|
      body = JSON.parse(request.body)
      body["method"] == "tools/call" && body.dig("params", "name") == "cognition_assist" &&
        request.headers["Mcp-Session-Id"] == "session-1"
    }).to have_been_made.once
  end

  it "preserves Cognition's explicit no-match response" do
    stub_request(:post, described_class::ENDPOINT.to_s)
      .to_return(
        { status: 200, body: fixture("initialize"), headers: { "Mcp-Session-Id" => "session-1" } },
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
end
