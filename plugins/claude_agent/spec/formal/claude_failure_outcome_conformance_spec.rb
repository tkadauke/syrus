require "rails_helper"
require_relative "../support/claude_process"

RSpec.describe "Claude failure outcome model conformance" do
  include ClaudeProcess

  cases = FormalConformance.cases("claude_failure_outcome")

  it "matches recorded API errors and rate-limit window events" do
    cases.each do |example|
      window = { status: example.fetch("window_status"), rateLimitType: example.fetch("window_type") }
      error = { type: "assistant", isApiErrorMessage: true, error: example.fetch("error"), apiErrorStatus: example.fetch("status") }
      stub_claude_process(lines: [ { type: "rate_limit_event", rate_limit_info: window }.to_json, error.to_json ])

      result = ClaudeInvocation.new("/tmp", prompt: "test", oauth_token: "test", log_sink: ->(*, **) { }).run
      outcome = result.outcome
      expect(outcome).to eq(example.fetch("outcome")), "Claude classified #{example.inspect} as #{outcome.inspect}"
      expect(example.fetch("action")).to eq({ "provider_usage_limit" => "defer", "provider_auth_expired" => "escalate" }.fetch(outcome, "fail"))
    end
  end
end
