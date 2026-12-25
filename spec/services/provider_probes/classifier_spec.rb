require "rails_helper"

RSpec.describe ProviderProbes::Classifier do
  let(:expected) { { "token" => "abc" } }

  def outcome(**attrs)
    Syrus::Host::ProviderProbes::Outcome.new(
      **{ success: true, timed_out: false, outcome: "success", exit_status: 0, process_outcome: "succeeded" }.merge(attrs)
    )
  end

  def classify(outcome:, calls: [])
    described_class.call(outcome: outcome, calls: calls, expected: expected)
  end

  it "passes when a recorded call carries exactly the required arguments" do
    verdict = classify(outcome: outcome, calls: [ { "token" => "x" }, expected ])

    expect(verdict).to have_attributes(result: "passed", code: nil)
  end

  it "still passes when the process failed after the required call was made" do
    verdict = classify(outcome: outcome(success: false, exit_status: 1, outcome: "error_max_turns"), calls: [ expected ])

    expect(verdict.result).to eq("passed")
  end

  it "does not accept a call with extra or missing arguments" do
    expect(classify(outcome: outcome, calls: [ { "token" => "abc", "extra" => 1 } ]).result).to eq("wrong_arguments")
    expect(classify(outcome: outcome, calls: [ {} ]).result).to eq("wrong_arguments")
  end

  it "reports tool_not_called when a clean start recorded no call" do
    expect(classify(outcome: outcome)).to have_attributes(result: "tool_not_called", code: nil)
  end

  it "reports timeout before any other failure" do
    verdict = classify(outcome: outcome(success: false, timed_out: true, exit_status: nil, outcome: "process_start_failed"))

    expect(verdict.result).to eq("timeout")
  end

  %w[process_start_failed mcp_sidecar_failed provider_not_configured].each do |code|
    it "reports start_failed with #{code} for that provider outcome" do
      verdict = classify(outcome: outcome(success: false, exit_status: 1, outcome: code))

      expect(verdict).to have_attributes(result: "start_failed", code: code)
    end
  end

  [ 126, 127 ].each do |status|
    it "reports start_failed when the command exited #{status}" do
      verdict = classify(outcome: outcome(success: false, exit_status: status, outcome: nil))

      expect(verdict).to have_attributes(result: "start_failed", code: "command_not_started")
    end
  end

  it "reports provider_error with the problem code a known provider outcome maps to" do
    {
      ProviderAuthFailure::OUTCOME => "provider_auth_expired",
      ProviderUsageLimit::OUTCOME => "provider_usage_limit",
      ProviderModelUnsupported::OUTCOME => "provider_model_unsupported",
      "error_max_turns" => "agent_max_turns",
      "process_failed" => "provider_transient"
    }.each do |provider_outcome, code|
      verdict = classify(outcome: outcome(success: false, exit_status: 1, outcome: provider_outcome))

      expect(verdict).to have_attributes(result: "provider_error", code: code)
    end
  end

  it "keeps an unmapped outcome as the code and falls back when there is none" do
    expect(classify(outcome: outcome(success: false, exit_status: 1, outcome: "brand_new")).code).to eq("brand_new")
    expect(classify(outcome: outcome(success: false, exit_status: 1, outcome: nil)).code).to eq("provider_failure")
  end

  it "only produces results the probe record accepts" do
    expect(ProviderProbe::RESULTS).to eq(described_class::RESULTS)
  end
end
