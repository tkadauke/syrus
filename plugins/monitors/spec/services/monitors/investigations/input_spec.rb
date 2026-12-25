require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_investigations"

RSpec.describe Monitors::Investigations::Input, :monitors do
  include ActiveJob::TestHelper

  let(:monitor) { investigable_monitor(policy: "alert_only") }
  let(:target) { monitor.target }

  before { enable_monitors_plugin }

  # A passing run, a deploy, then a failure that is confirmed by two failing
  # repeats, with evidence on the failing step.
  def confirmed_incident_with_evidence
    last_pass = finish_run(monitor, "passed")
    last_pass.update_columns(started_at: 2.hours.ago, target_revision: "abc123")
    Monitors::DeployEvent.create!(target: target, old_revision: "abc123", new_revision: "def456", source: "detected", occurred_at: 1.hour.ago)
    flaked = finish_run(monitor, "assertion_failed")
    repeat = finish_repeat(flaked, "passed")
    [ flaked, repeat ].each { |run| run.update_columns(started_at: 3.hours.ago) }
    incident = open_investigable_incident(monitor)
    failing = incident.failing_root_run
    failing.update_columns(target_revision: "def456")
    result = failing.step_results.find_by!(step_id: "health")
    result.artifacts.create!(kind: "response_body", content_type: "application/json", content: '{"state":"down"} Authorization: Bearer s3cr3t-token-value', byte_size: 55)
    result.artifacts.create!(kind: "console_log", content_type: "text/plain", content: "boom " * 20_000, byte_size: 100_000)
    result.artifacts.create!(kind: "screenshot", content_type: "image/png", payload_blob: "png-bytes", byte_size: 9)
    incident
  end

  it "carries the whole failing run: version, results, evidence, repeats, last pass, flakes and deploys" do
    incident = confirmed_incident_with_evidence
    monitor.current_version.update_columns(definition: monitor.definition.merge("variables" => { "region" => "eu", "api_token" => "hunter22-secret" }))
    failing = incident.failing_root_run

    input = described_class.new(incident.reload).call

    expect(input.keys).to match_array(%w[incident monitor target version failing_run confirmation_repeats last_passing_run flake_history revisions])
    expect(input["incident"]).to include("step_id" => "health", "outcome_code" => "assertion_failed", "failing_run_id" => failing.id)
    expect(input["monitor"]).to include("name" => monitor.name, "alert_policy" => "alert_only", "flake_count" => 1)
    expect(input["target"]).to include("name" => target.name, "repository" => investigation_repository.slug)
    expect(input["version"]).to include("number" => 1)
    expect(input["version"]["definition"]["steps"].first).to include("id" => "health", "assertions" => be_present)
    expect(input["version"]["definition"]["variables"]).to eq("region" => "eu", "api_token" => "[REDACTED]")

    run = input["failing_run"]
    expect(run).to include("run_id" => failing.id, "teardown" => [])
    step = run["steps"].find { |entry| entry["id"] == "health" }
    expect(step).to include("outcome" => "assertion_failed", "fields" => include("expected" => 200, "actual" => 500), "config" => be_present)
    kinds = step["artifacts"].to_h { |artifact| [ artifact["kind"], artifact ] }
    expect(kinds.keys).to match_array(%w[response_body console_log screenshot])
    expect(kinds["response_body"]["content"]).not_to include("s3cr3t-token-value")
    expect(kinds["console_log"]).to include("truncated" => true)
    expect(kinds["console_log"]["content"].bytesize).to be <= described_class::ARTIFACT_BYTES
    expect(kinds["screenshot"]).to include("content" => nil, "binary" => true)

    expect(input["confirmation_repeats"].map { |repeat| repeat["repeat_of_run_id"] }).to eq([ failing.id, failing.id ])
    expect(input["last_passing_run"]).to include("target_revision" => "abc123")
    expect(input["last_passing_run"]["steps"].first).to include("outcome" => "passed")
    expect(input["flake_history"]).to include("count" => 1, "recent_flaked_run_ids" => be_present)
    expect(input["revisions"]).to include("at_failure" => "def456", "at_last_pass" => "abc123")
    expect(input["revisions"]["deploys_between"].map { |deploy| deploy["new_revision"] }).to eq([ "def456" ])
  end

  it "includes the source of the shared modules the version pins" do
    shared = Monitors::SharedModule.create!(name: "helpers")
    shared.versions.create!(number: 1, source: "export const answer = 42")
    shared.update!(current_version: shared.versions.first)
    incident = confirmed_incident_with_evidence
    incident.first_run.monitor_version.update_columns(definition: monitor.definition.merge("modules" => [ { "name" => "helpers", "version" => 1 } ]))

    modules = described_class.new(incident.reload).call.dig("version", "modules")

    expect(modules).to eq([ { "name" => "helpers", "version" => 1, "source" => "export const answer = 42" } ])
  end

  it "keeps the total of artifact text within its budget" do
    incident = confirmed_incident_with_evidence
    result = incident.failing_root_run.step_results.find_by!(step_id: "health")
    10.times { result.artifacts.create!(kind: "script_log", content_type: "text/plain", content: "line " * 20_000, byte_size: 100_000) }

    texts = described_class.new(incident.reload).call.dig("failing_run", "steps").flat_map { |step| step["artifacts"] }.filter_map { |artifact| artifact["content"] }

    expect(texts.sum(&:bytesize)).to be <= described_class::TOTAL_ARTIFACT_BYTES
  end

  it "reads as the description of the Job it starts" do
    incident = confirmed_incident_with_evidence

    prompt = Monitors::Investigations::Prompt.new(incident.reload).to_s

    expect(prompt).to include("submit_monitor_investigation", *Monitors::Verdict.names, *Monitors::Investigations::Proposals.kinds)
    expect(prompt).to include("\"deploys_between\"")
    expect(prompt).not_to include("s3cr3t-token-value")
  end
end
