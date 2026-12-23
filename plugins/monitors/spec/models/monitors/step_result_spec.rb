require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::StepResult, :monitors do
  let(:run) { create_run(create_monitor_with_version, state: "running") }

  def build(outcome:, fields:, **extra)
    run.step_results.build({ step_id: "health", position: 0, outcome: outcome, fields: fields, duration_ms: 12 }.merge(extra))
  end

  {
    "passed" => {},
    "assertion_failed" => { "assertion" => "a", "expected" => 1, "actual" => 2, "observed_at" => "body" },
    "timeout" => { "deadline" => 10, "last_state" => "pending" },
    "unreachable" => { "host" => "x", "error_class" => "ECONNREFUSED" },
    "auth_failed" => { "credential" => "api" },
    "script_error" => { "error_class" => "TypeError", "stack" => "at x" },
    "setup_failed" => { "subject" => "variable:token" },
    "skipped" => { "reason" => "earlier_step_failed" }
  }.each do |outcome, fields|
    it "accepts #{outcome} with exactly its fields" do
      expect(build(outcome: outcome, fields: fields)).to be_valid
    end

    it "rejects #{outcome} with a missing or extra field" do
      expect(build(outcome: outcome, fields: fields.merge("extra" => 1))).not_to be_valid
      expect(build(outcome: outcome, fields: fields.except(fields.keys.first))).not_to be_valid if fields.any?
    end
  end

  it "has the outcomes of the design" do
    expect(Monitors::Outcomes.names).to eq(%w[passed assertion_failed timeout unreachable auth_failed script_error setup_failed skipped])
  end

  it "rejects an unknown outcome" do
    expect(build(outcome: "exploded", fields: {})).not_to be_valid
  end

  it "rejects a skip reason that is not a typed reason" do
    expect(build(outcome: "skipped", fields: { "reason" => "because" })).not_to be_valid
  end

  it "treats only the failing outcomes as failing" do
    failing = Monitors::Outcomes::REGISTRY.values.select(&:failing?).map(&:name)

    expect(failing).to contain_exactly("assertion_failed", "timeout", "unreachable", "auth_failed", "script_error", "setup_failed")
  end

  it "is unique per step and phase within a run" do
    build(outcome: "passed", fields: {}).save!

    expect(build(outcome: "passed", fields: {}, position: 1)).not_to be_valid
    expect(build(outcome: "passed", fields: {}, position: 1, phase: "teardown")).to be_valid
  end

  it "is not changed after it was recorded" do
    result = build(outcome: "passed", fields: {})
    result.save!

    expect(result.update(duration_ms: 99)).to be(false)
  end
end
