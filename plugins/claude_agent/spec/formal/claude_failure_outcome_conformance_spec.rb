require "rails_helper"

RSpec.describe "Claude failure outcome model conformance" do
  cases = FormalConformance.cases("claude_failure_outcome")

  it "matches recorded API errors and rate-limit window events" do
    invocation = ClaudeInvocation.allocate
    cases.each do |example|
      invocation.instance_variable_set(:@rate_limit_info, {
        "status" => example.fetch("window_status"), "rateLimitType" => example.fetch("window_type")
      })
      event = { "error" => example.fetch("error"), "apiErrorStatus" => example.fetch("status") }
      outcome = if invocation.send(:usage_window_exhausted?)
        Syrus::Host::ProviderUsageLimit::OUTCOME
      else
        invocation.send(:api_error_outcome, event)
      end

      expect(outcome).to eq(example.fetch("outcome"))
      expect(example.fetch("action")).to eq({ "provider_usage_limit" => "defer", "provider_auth_expired" => "escalate" }.fetch(outcome, "fail"))
    end
  end
end
