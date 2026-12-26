require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"

# Conformance (formal/ORACLE.md): retention_safety.json crosses invalid
# settings, the accepted one-day minimum and the production defaults. Each
# case reads the real settings and runs the real purge against records at the
# maximum ages protected by the model's queue, run and proof-validity bounds.
RSpec.describe "Retention model conformance", :monitors do
  cases = FormalConformance.cases("retention_safety")
  now = Time.zone.local(2027, 1, 4, 12, 0, 0)

  it "covers the validator bounds" do
    expect(cases.size).to eq(25)
    expect(cases.map { |example| example["step_result_setting"] }.uniq).to eq([-1, 0, 1, 14, 90])
    expect(cases.map { |example| example["artifact_setting"] }.uniq).to eq([-1, 0, 1, 14, 90])
  end

  cases.each do |example|
    it "keeps protected data with result setting #{example['step_result_setting']} and artifact setting #{example['artifact_setting']}" do
      set_plugin_setting("step_result_retention_days", example["step_result_setting"])
      set_plugin_setting("artifact_retention_days", example["artifact_setting"])

      monitor = create_monitor_with_version
      run = create_run(monitor, state: "running")
      result = run.step_results.create!(step_id: "health", position: 0, outcome: "passed", fields: {}, duration_ms: 1)
      artifact = result.artifacts.create!(kind: "response_body", content: "ok", byte_size: 2)
      [run, result, artifact].each { |record| record.update_columns(created_at: now - 130.minutes) }

      target = create_target
      dry_run = service.dry_run(definition, target: target).value
      dry_run.update_columns(state: "passed", in_flight_monitor_id: nil,
        created_at: now - 190.minutes, finished_at: now - Monitors::DryRunProof::VALIDITY)

      Monitors::Retention.new.call(now: now)

      expect(Monitors::RunSettings.step_result_retention_days).to eq(example["step_result_days"])
      expect(Monitors::RunSettings.artifact_retention_days).to eq(example["artifact_days"])
      expect(Monitors::StepResult.exists?(result.id)).to eq(example["in_flight_result_kept"])
      expect(Monitors::Artifact.exists?(artifact.id)).to eq(example["in_flight_artifact_kept"])
      expect(Monitors::Run.exists?(dry_run.id)).to eq(example["valid_proof_kept"])
    end
  end
end
