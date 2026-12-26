require "rails_helper"

# Conformance (formal/ORACLE.md): the generated fixture pins the model to the
# real stall thresholds and every step type's duration fields.
RSpec.describe "Monitor stall safety model conformance", :monitors do
  cases = FormalConformance.cases("stall_safety")

  it "covers every registered step type and its full-budget fields" do
    expect(cases.map { |example| example["step_type"] }).to match_array(Monitors::StepTypes.names)

    cases.each do |example|
      type = Monitors::StepTypes.fetch(example.fetch("step_type"))
      budget_fields = type.fields.select do |field|
        field.kind == :integer && field.options[:max] == Monitors::StepTypes::Base::FIELD_BUDGET
      end.map(&:key)

      expect(budget_fields).to eq(example.fetch("budget_fields"))
      expect(example.fetch("field_budget_ms")).to eq(Monitors::StepTypes::Base::FIELD_BUDGET)
      script_assertion = Monitors::AssertionTypes.fetch("script")
      accepted = Monitors::Report.new
      script_assertion.validate({ "type" => "script", "source" => "export default () => {}",
        "timeout_ms" => example.fetch("script_assertion_budget_ms") }, path: [ "assertions", 0 ], report: accepted)
      expect(accepted.refusals).to be_empty

      rejected = Monitors::Report.new
      script_assertion.validate({ "type" => "script", "source" => "export default () => {}",
        "timeout_ms" => example.fetch("script_assertion_budget_ms") + 1 }, path: [ "assertions", 0 ], report: rejected)
      expect(rejected.refusals.map(&:code)).to include(:assertion_field_invalid)
      expect(example.fetch("stall_ms")).to eq(Monitors::RunSettings::STALL_SECONDS.in_milliseconds)
      expect(example.fetch("heartbeat_interval_ms")).to eq(
        Monitors::RunSettings::STALL_SECONDS.in_milliseconds / Monitors::RunChannel::HEARTBEAT_FRACTION
      )
      expect(example.fetch("sweep_threshold_ms")).to eq(Monitors::RunSettings::STALL_SECONDS.in_milliseconds * 2)
      expect(example.fetch("safe")).to be(true)
    end
  end
end
