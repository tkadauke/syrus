require "rails_helper"

RSpec.describe "Muse failure outcome model conformance" do
  cases = FormalConformance.cases("muse_failure_outcome")

  it "matches recorded terminal payloads and process startup failures" do
    invocation = MuseInvocation.allocate
    cases.each do |example|
      outcome = if example.fetch("started")
        invocation.send(:structured_failure_outcome, {
          "code" => example.fetch("code"), "error_type" => example.fetch("error_type")
        })
      else
        MuseInvocation::START_FAILED_OUTCOME
      end

      expect(outcome).to eq(example.fetch("outcome"))
      expect(example.fetch("action")).to eq({ "provider_usage_limit" => "defer", "provider_auth_expired" => "escalate", "process_start_failed" => "escalate" }.fetch(outcome, "fail"))
    end
  end
end
