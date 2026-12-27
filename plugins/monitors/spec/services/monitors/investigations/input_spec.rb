require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_investigations"

RSpec.describe Monitors::Investigations::Input, :monitors do
  include ActiveSupport::Testing::TimeHelpers

  let!(:admin) { Factories.user(admin: true) }
  let(:monitor) { investigated_monitor(alert_policy: "alert_only") }
  let(:incident) { @incident }

  before do
    enable_monitors_plugin
    # A passing run, a flake and a deploy before the confirmed failure.
    travel_to(3.hours.ago) { @passing = finish_run(monitor, "passed") }
    travel_to(2.hours.ago) do
      flaked = finish_run(monitor, "assertion_failed")
      @flake_repeat = finish_repeat(flaked, "passed")
    end
    @flake_repeat.update_columns(target_revision: "rev-1")
    @deploy = Monitors::DeployEvent.create!(target: monitor.target, old_revision: "rev-1", new_revision: "rev-2", source: "detected", occurred_at: 90.minutes.ago)
    @incident = incident_for(monitor)
    @incident.first_run.repeat_of_run.update_columns(target_revision: "rev-2")
    Monitors::Artifact.create!(
      step_result: @incident.first_run.repeat_of_run.step_results.first, kind: "response_body", content: "Bearer abcdef1234567890 {\"state\":\"down\"}",
      byte_size: 40, content_type: "application/json"
    )
  end

  subject(:input) { described_class.new(incident) }

  it "names every section of the whole failing run" do
    expect(input.sections.keys).to eq(described_class::SECTIONS)
    expect(input.overview[:sections]).to eq(described_class::SECTIONS.map { |name| { name: name, available: true } })
  end

  it "carries the version that ran, with its steps, assertions and script source" do
    version = input.section("version")

    expect(version["number"]).to eq(1)
    expect(version["definition"]["steps"].first).to include("id" => "health")
    expect(version["definition"]["steps"].first["assertions"].map { |assertion| assertion["id"] }).to eq(%w[status_ok state_ok fast])
  end

  it "carries every step result with its typed outcome and fields, and its artifacts" do
    run = input.section("failing_run")
    step = run["steps"].find { |candidate| candidate["id"] == "health" }

    expect(run["run"]).to include("id" => incident.first_run.repeat_of_run_id, "target_revision" => "rev-2")
    expect(step).to include("outcome" => "assertion_failed")
    expect(step["fields"]).to include("assertion" => "status_ok", "expected" => 200, "actual" => 500)
    expect(step["artifacts"].sole).to include("kind" => "response_body")
  end

  it "redacts secrets from every stored value" do
    body = input.section("failing_run")["steps"].find { |step| step["id"] == "health" }["artifacts"].sole["content"]

    expect(body).not_to include("abcdef1234567890")
    expect(body).to include("[REDACTED]")
  end

  it "carries the confirmation repeats" do
    repeats = input.section("confirmation_repeats")

    expect(repeats["count"]).to eq(2)
    expect(repeats["runs"].map { |run| run["run"]["trigger"] }).to eq(%w[confirmation_repeat confirmation_repeat])
  end

  it "carries the last passing run for comparison" do
    expect(input.section("last_passing_run")["run"]).to include("id" => @flake_repeat.id, "state" => "passed")
    expect(input.overview[:last_passing_run_id]).to eq(@flake_repeat.id)
  end

  it "carries the flake history" do
    history = input.section("flake_history")

    expect(history["flake_count"]).to eq(1)
    expect(history["recent_flaked_runs"].sole).to include("step_id" => "health", "outcome" => "assertion_failed")
  end

  it "carries the revisions at the failure and the last pass, and the deploys in between" do
    revisions = input.section("revisions")

    expect(revisions).to include("at_failure" => "rev-2", "at_last_passing_run" => "rev-1")
    expect(revisions["deploys_between"].sole).to include("new_revision" => "rev-2")
  end

  it "reports a missing last passing run as unavailable" do
    never_passed = incident_for(investigated_monitor(alert_policy: "alert_only"))
    input = described_class.new(never_passed)

    expect(input.section("last_passing_run")).to be_nil
    expect(input.overview[:sections].find { |section| section[:name] == "last_passing_run" }).to eq({ name: "last_passing_run", available: false })
  end

  it "has no section it does not name" do
    expect(input.section("secrets")).to be_nil
  end
end
