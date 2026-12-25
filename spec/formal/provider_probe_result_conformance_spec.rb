require "rails_helper"

# Conformance (formal/ORACLE.md): the fixture is every combination of the five
# facts the model abstracts the probe's structured inputs to. Each example builds
# concrete inputs for those facts and compares the real Classifier's result with
# the model's.
RSpec.describe "ProviderProbeResult model conformance" do
  expected = { "token" => "required" }

  def calls_for(example, expected)
    return [ expected ] if example.fetch("matched")
    return [ { "token" => "other" } ] if example.fetch("any_call")

    []
  end

  def outcome_for(example)
    Syrus::Host::ProviderProbes::Outcome.new(
      success: example.fetch("succeeded"),
      timed_out: example.fetch("timed_out"),
      outcome: example.fetch("could_not_start") ? "process_start_failed" : "success",
      exit_status: 0,
      process_outcome: nil
    )
  end

  FormalConformance.cases("provider_probe_result").each do |example|
    it "agrees with the model for #{example.except('result').to_json}" do
      verdict = ProviderProbes::Classifier.call(outcome: outcome_for(example), calls: calls_for(example, expected), expected: expected)

      expect(verdict.result).to eq(example.fetch("result"))
    end
  end
end
