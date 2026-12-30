require "rails_helper"
require_relative "../support/codex_process"

RSpec.describe "Codex failure outcome model conformance" do
  include CodexProcess

  cases = FormalConformance.cases("codex_failure_outcome")

  it "matches recorded structured failure payloads and event ordering" do
    cases.each do |example|
      raw = { "status" => example.fetch("status"), "error" => { "code" => example.fetch("code") } }
      lines = []
      if example.fetch("prior").present?
        prior = { "provider_auth_expired" => { status: 401 } }.fetch(example.fetch("prior"))
        lines << { type: "error", message: prior.to_json }
      end
      lines << { type: "turn.failed", error: example.fetch("incoming") == "generic" ? "turn failed" : raw }
      result = run_codex_events(*lines)

      expect(result.outcome).to eq(example.fetch("outcome")), example.inspect
      expect(example.fetch("action")).to eq({ "provider_usage_limit" => "defer", "provider_auth_expired" => "escalate" }.fetch(result.outcome, "fail"))
    end
  end
end
