require "rails_helper"

RSpec.describe "Codex failure outcome model conformance" do
  cases = FormalConformance.cases("codex_failure_outcome")

  it "matches recorded structured failure payloads and event ordering" do
    cases.each do |example|
      raw = { "status" => example.fetch("status"), "error" => { "code" => example.fetch("code") } }
      classified = CodexErrorClassifier.outcome_for(raw) || "turn_failed"
      metadata = { outcome: example.fetch("prior").presence }
      update = { outcome: example.fetch("incoming") == "generic" ? "turn_failed" : classified }
      CodexInvocation.new("/tmp/wkt", prompt: "P", api_key: "sk-test").send(:merge_event_update!, metadata, update)

      expect(metadata.fetch(:outcome)).to eq(example.fetch("outcome"))
      expect(example.fetch("action")).to eq({ "provider_usage_limit" => "defer", "provider_auth_expired" => "escalate" }.fetch(metadata[:outcome], "fail"))
    end
  end
end
