require "rails_helper"
require_relative "../support/muse_spec_support"

RSpec.describe "Muse failure outcome model conformance" do
  include MuseSpecSupport
  include_context "isolated Muse workspace"

  cases = FormalConformance.cases("muse_failure_outcome")

  it "matches recorded terminal payloads and process startup failures" do
    expect(cases).not_to be_empty
    cases.each do |example|
      stub_muse_processes do |request|
        expect(flag_value(request.fetch(:command), "--workspace")).to eq(muse_workspace)
        raise Errno::ENOENT, "muse" unless example.fetch("started")

        payload = example.slice("code", "error_type").merge("message" => "failure")
        request.fetch(:on_output_line).call({ record_type: "event", payload_type: "run.terminal.failed", payload: }.to_json)
        process_result(exit_status: 1)
      end

      outcome = MuseInvocation.new(muse_workspace, prompt: "P", api_key: "test", transcript_policy: :exec_jsonl).run.outcome
      expect(outcome).to eq(example.fetch("outcome")), "Muse returned #{outcome.inspect} for #{example.inspect}"
      expect(example.fetch("action")).to eq({ "provider_usage_limit" => "defer", "provider_auth_expired" => "escalate", "process_start_failed" => "escalate" }.fetch(outcome, "fail"))
    end
  end
end
