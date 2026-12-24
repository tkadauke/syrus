require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::Retention, :monitors do
  let(:now) { Time.zone.local(2027, 1, 4, 12, 0, 0) }
  let(:monitor) { create_monitor_with_version }

  # A run with one result and one artifact, recorded `age` ago.
  def recorded_run(age, monitor: self.monitor, state: "passed")
    run = create_run(monitor, state: state)
    result = run.step_results.create!(step_id: "health", position: 0, outcome: "passed", fields: {}, duration_ms: 3)
    artifact = result.artifacts.create!(kind: "response_body", content: "ok", byte_size: 2)
    [ run, result, artifact ].each { |record| record.update_columns(created_at: age.ago(now)) }
    [ run, result, artifact ]
  end

  def purge = described_class.new.call(now: now)

  describe "the settings" do
    it "defaults to 90 days for step results and 14 days for artifacts" do
      expect(Monitors::RunSettings.step_result_retention_days).to eq(90)
      expect(Monitors::RunSettings.artifact_retention_days).to eq(14)
    end

    it "reads both from the instance's plugin settings" do
      set_plugin_setting("step_result_retention_days", 30)
      set_plugin_setting("artifact_retention_days", 3)

      expect(Monitors::RunSettings.step_result_retention_days).to eq(30)
      expect(Monitors::RunSettings.artifact_retention_days).to eq(3)
    end

    it "falls back to the default for a setting that is not a positive number" do
      set_plugin_setting("step_result_retention_days", 0)
      set_plugin_setting("artifact_retention_days", "soon")

      expect(Monitors::RunSettings.step_result_retention_days).to eq(90)
      expect(Monitors::RunSettings.artifact_retention_days).to eq(14)
    end

    it "is declared as a plugin setting with those defaults" do
      schema = Syrus::PluginRegistry.registered_manifest("monitors").config_schema.index_by { |entry| entry[:key] }

      expect(schema.fetch("step_result_retention_days")[:default]).to eq(90)
      expect(schema.fetch("artifact_retention_days")[:default]).to eq(14)
    end
  end

  describe "artifacts" do
    it "deletes artifacts older than 14 days and keeps the step result and the run" do
      run, result, old = recorded_run(15.days)
      _fresh_run, _fresh_result, fresh = recorded_run(13.days, monitor: create_monitor_with_version(name: "other"))

      purged = purge

      expect(purged.artifacts).to eq(1)
      expect(Monitors::Artifact.exists?(old.id)).to be(false)
      expect(Monitors::Artifact.exists?(fresh.id)).to be(true)
      expect(Monitors::StepResult.exists?(result.id)).to be(true)
      expect(Monitors::Run.exists?(run.id)).to be(true)
    end

    it "follows the artifact setting" do
      set_plugin_setting("artifact_retention_days", 3)
      _run, _result, artifact = recorded_run(4.days)

      purge

      expect(Monitors::Artifact.exists?(artifact.id)).to be(false)
    end
  end

  describe "step results" do
    it "deletes step results older than 90 days with their artifacts, and keeps the run for history" do
      run, old_result, old_artifact = recorded_run(91.days)
      _run, kept_result, _artifact = recorded_run(80.days, monitor: create_monitor_with_version(name: "other"))

      purged = purge

      expect(purged.step_results).to eq(1)
      expect(Monitors::StepResult.exists?(old_result.id)).to be(false)
      expect(Monitors::Artifact.exists?(old_artifact.id)).to be(false)
      expect(Monitors::StepResult.exists?(kept_result.id)).to be(true)
      expect(Monitors::Run.exists?(run.id)).to be(true)
      expect(run.reload).to be_passed
    end

    it "follows the step result setting" do
      set_plugin_setting("step_result_retention_days", 7)
      _run, result, _artifact = recorded_run(8.days)

      purge

      expect(Monitors::StepResult.exists?(result.id)).to be(false)
    end

    it "purges in batches until nothing old is left" do
      stub_const("#{described_class}::BATCH", 2)
      recorded = Array.new(5) { |index| recorded_run(100.days, monitor: create_monitor_with_version(name: "m#{index}")) }

      expect(purge.step_results).to eq(5)
      expect(Monitors::StepResult.where(id: recorded.map { |_run, result, _artifact| result.id })).to be_empty
    end
  end

  describe "dry runs" do
    let(:target) { create_target }
    let(:rules) { service }

    def finished_dry_run(age)
      run = rules.dry_run(definition, target: target).value
      run.step_results.create!(step_id: "health", position: 0, outcome: "passed", fields: {}, duration_ms: 1)
      run.update_columns(state: "passed", in_flight_monitor_id: nil, finished_at: age.ago(now), created_at: age.ago(now))
      run
    end

    it "deletes a dry run older than the step result retention with its results" do
      old = finished_dry_run(91.days)
      recent = finished_dry_run(2.days)

      purged = purge

      expect(purged.dry_runs).to eq(1)
      expect(Monitors::Run.exists?(old.id)).to be(false)
      expect(Monitors::StepResult.where(run_id: old.id)).to be_empty
      expect(Monitors::Run.exists?(recent.id)).to be(true)
    end

    it "keeps a dry run that is still in flight" do
      pending_run = rules.dry_run(definition, target: target).value
      pending_run.update_columns(created_at: 200.days.ago(now))

      purge

      expect(Monitors::Run.exists?(pending_run.id)).to be(true)
    end

    it "never touches a monitor's runs, only their results" do
      run, = recorded_run(200.days)

      expect(purge.dry_runs).to eq(0)
      expect(Monitors::Run.exists?(run.id)).to be(true)
    end
  end

  it "does nothing when nothing is old" do
    recorded_run(1.day)

    expect(purge).to eq(described_class::Purged.new(artifacts: 0, step_results: 0, dry_runs: 0))
  end
end
