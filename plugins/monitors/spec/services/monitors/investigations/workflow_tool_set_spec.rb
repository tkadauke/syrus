require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_investigations"

RSpec.describe Monitors::WorkflowToolSet, :monitors do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:monitor) { investigated_monitor }
  let(:incident) { incident_for(monitor) }
  let(:investigation) { incident.investigation }
  let(:run) { investigation.job.runs.first }
  let(:server_context) { { run: run } }

  before { enable_monitors_plugin }

  def call(name, arguments = {})
    response = described_class.new.handle(name, arguments, server_context)
    body = JSON.parse(response.content.first[:text]) rescue response.content.first[:text]
    [ response, body ]
  end

  it "offers the investigation tools, with descriptors, to the agent of an investigation Job" do
    context = Syrus::Host::ToolContext.from_server_context(server_context)

    expect(described_class.available_for_context?(context)).to be(true)
    definitions = described_class.tool_definitions(context: context)
    expect(definitions.map { |definition| definition[:name] }).to match_array(Monitors::PermissionProvider::INVESTIGATION_OPERATIONS.keys)
    expect(definitions.map { |definition| definition[:name] }).to include("read_monitor_investigation_input", "submit_monitor_investigation")
    expect(definitions.map { |definition| definition[:capability_descriptor] }).to all(be_present)
  end

  it "offers nothing to any other Job, role or when the plugin is off" do
    other = Factories.job_with_run(repository: investigation_repository)
    other_context = Syrus::Host::ToolContext.from_server_context(run: other.runs.first)

    expect(described_class.available_for_context?(other_context)).to be(false)
    expect(described_class.tool_definitions(context: other_context)).to eq([])
    response, = described_class.new.handle("submit_monitor_investigation", { verdict: "environment" }, { run: other.runs.first })
    expect(response.error?).to be(true)
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    expect(described_class.available_for_context?(Syrus::Host::ToolContext.from_server_context(server_context))).to be(false)
  end

  describe "read_monitor_investigation_input" do
    it "lists the incident and the sections without arguments" do
      response, body = call("read_monitor_investigation_input")

      expect(response.error?).to be(false)
      expect(body.fetch("failure")).to eq(body.fetch("incident"))
      expect(body.fetch("failure_id")).to eq(incident.id)
      expect(body["incident"]).to include("id" => incident.id, "step_id" => "health")
      expect(body["sections"].map { |section| section["name"] }).to eq(Monitors::Investigations::Input::SECTIONS)
    end

    it "returns a section in full" do
      _, body = call("read_monitor_investigation_input", { section: "failing_run" })

      expect(body).to include("section" => "failing_run")
      expect(body["data"]["steps"].first).to include("id" => "health", "outcome" => "assertion_failed")
    end

    it "refuses an unknown section" do
      response, = call("read_monitor_investigation_input", { section: "everything" })

      expect(response.error?).to be(true)
    end

    it "returns a text artifact and a screenshot of the failing run, and refuses one of another monitor" do
      result = incident.last_run.step_results.first
      log = Monitors::Artifact.create!(step_result: result, kind: "console_log", content: "boom", byte_size: 4)
      shot = Monitors::Artifact.create!(step_result: result, kind: "screenshot", payload_blob: "png-bytes", byte_size: 9, content_type: "image/png")
      foreign = Monitors::Artifact.create!(step_result: incident_for(investigated_monitor(alert_policy: "alert_only")).last_run.step_results.first, kind: "console_log", content: "no", byte_size: 2)

      _, text = call("read_monitor_investigation_input", { artifact_id: log.id })
      image, = call("read_monitor_investigation_input", { artifact_id: shot.id })
      refused, body = call("read_monitor_investigation_input", { artifact_id: foreign.id })

      expect(text).to include("kind" => "console_log", "content" => "boom")
      expect(image.content.first).to include(type: "image", mimeType: "image/png")
      expect(refused.error?).to be(true)
      expect(body["error"]["code"]).to eq("evidence_reference_unknown")
    end
  end

  describe "submit_monitor_investigation" do
    it "records the verdict, the evidence and the one proposal for the agent's own investigation" do
      response, body = call("submit_monitor_investigation", {
        verdict: "product_regression", summary: "Deploy broke it", evidence: [ step_result_ref(incident) ],
        proposal: { kind: "fix_job", title: "Fix it", description: "Details" }
      })

      expect(response.error?).to be(false)
      expect(body.fetch("failure_id")).to eq(incident.id)
      expect(body).to include("verdict" => "product_regression", "proposal_kind" => "fix_job", "decision" => "pending", "escalated" => false)
      expect(investigation.reload).to have_attributes(state: "reported", verdict: "product_regression")
    end

    it "refuses with typed reasons a verdict the investigation cannot take" do
      response, body = call("submit_monitor_investigation", { verdict: "environment" })

      expect(response.error?).to be(true)
      expect(body["error"]["code"]).to eq("proposal_required")
      expect(investigation.reload).to be_started
    end

    it "reports an inconclusive verdict as escalated" do
      _, body = call("submit_monitor_investigation", { verdict: "inconclusive" })

      expect(body).to include("verdict" => "inconclusive", "escalated" => true, "decision" => nil)
    end
  end
end
