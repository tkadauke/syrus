require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"
require_relative "../../../support/monitor_tools"
require_relative "../../../support/monitor_investigations"

# The agent's side of an investigation. Its Job is a real investigation-only
# Job; the tool calls are made through the tool set with the Job's own run
# context, the same path the agent takes through the MCP sidecar (no agent
# process is started).
RSpec.describe "Monitor investigation reports", :monitors do
  include ActiveJob::TestHelper

  let(:monitor) { investigable_monitor(policy: "alert_only") }
  let(:incident) { open_investigable_incident(monitor) }
  let!(:investigation) { start_investigation(incident) }

  before { enable_monitors_plugin }

  def deploy = Monitors::DeployEvent.create!(target: monitor.target, old_revision: "a1", new_revision: "b2", source: "detected", occurred_at: 1.hour.ago)

  describe "the tools an investigation agent has" do
    it "offers the read tools and the report tool to the investigation's Job only" do
      context = Syrus::Host::ToolContext.from_server_context(agent_context(investigation))
      other = Factories.job_with_run(repository: investigation_repository)

      names = Monitors::WorkflowToolSet.tool_definitions(context: context).map { |definition| definition[:name] }

      expect(names).to eq(%w[monitor_show monitor_runs submit_monitor_investigation])
      expect(Monitors::WorkflowToolSet.tool_definitions(context: context).map { |definition| definition[:capability_descriptor] }).to all(be_present)
      expect(Monitors::WorkflowToolSet.available_for_context?(context)).to be(true)
      expect(Monitors::WorkflowToolSet.available_for_context?(Syrus::Host::ToolContext.from_run(Run.where(job_id: other.id).first))).to be(false)
    end

    it "lets the agent read the monitor and the failing run behind its input" do
      show, shown = Monitors::WorkflowToolSet.new.handle("monitor_show", { "monitor_id" => monitor.id }, agent_context(investigation)).then { |r| [ r, JSON.parse(r.content.first[:text]) ] }
      runs, ran = Monitors::WorkflowToolSet.new.handle("monitor_runs", { "run_id" => incident.failing_root_run.id }, agent_context(investigation)).then { |r| [ r, JSON.parse(r.content.first[:text]) ] }

      expect(show.error?).to be(false)
      expect(shown.dig("monitor", "name")).to eq(monitor.name)
      expect(runs.error?).to be(false)
      expect(ran.dig("run", "id")).to eq(incident.failing_root_run.id)
    end

    it "refuses the tools to the Job of anything else" do
      other = Factories.job_with_run(repository: investigation_repository)

      response = Monitors::WorkflowToolSet.new.handle("monitor_show", { "monitor_id" => monitor.id }, { run: Run.where(job_id: other.id).first })

      expect(JSON.parse(response.content.first[:text]).dig("error", "code")).to eq("not_a_monitor_investigation")
    end
  end

  describe "each verdict" do
    it "records product_regression with a fix Job proposal and waits for the operator" do
      response, body = report_for(investigation)

      expect(response.error?).to be(false)
      expect(body).to include("verdict" => "product_regression", "proposal_state" => "proposed", "escalated" => false)
      expect(investigation.reload).to have_attributes(state: "reported", verdict: "product_regression", proposal_state: "proposed", escalation_reason: nil)
      expect(investigation.proposal).to eq(fix_job_proposal)
      expect(investigation.evidence).to eq([ { "type" => "step_result", "id" => failing_step_result(incident).id } ])
      expect(Job.where(kind: "direct", investigation: false).count).to eq(0)
    end

    it "records environment with a monitor change proposal" do
      change = { "kind" => "monitor_change", "settings" => { "interval_minutes" => 10 }, "reason" => "The environment is slower than the interval allows." }

      _, body = report_for(investigation, verdict: "environment", proposal: change)

      expect(body).to include("verdict" => "environment", "proposal_state" => "proposed")
      expect(investigation.reload.proposal).to eq(change)
    end

    it "records provider_outage with a rollback of a named deploy" do
      event = deploy

      _, body = report_for(investigation, verdict: "provider_outage", proposal: { "kind" => "rollback", "deploy_event_id" => event.id, "reason" => "Everything broke after it." })

      expect(body).to include("verdict" => "provider_outage")
      expect(investigation.reload.proposal).to include("kind" => "rollback", "deploy_event_id" => event.id, "old_revision" => "a1", "new_revision" => "b2")
    end

    it "records monitor_defect with a monitor change" do
      change = { "kind" => "monitor_change", "definition" => monitor.definition, "reason" => "The assertion is wrong." }

      _, body = report_for(investigation, verdict: "monitor_defect", proposal: change)

      expect(body).to include("verdict" => "monitor_defect")
    end

    it "records inconclusive with no proposal and escalates it to the operator once" do
      response, body = report_for(investigation, verdict: "inconclusive", proposal: nil)

      expect(response.error?).to be(false)
      expect(body).to include("verdict" => "inconclusive", "proposal_state" => nil, "escalated" => true)
      expect(investigation.reload).to have_attributes(state: "reported", escalation_reason: "inconclusive", proposal: nil, escalated_at: be_present)
      expect(Notification.where(kind: "monitor_investigation_escalated").count).to eq(1)
    end
  end

  describe "refusals" do
    it "refuses with typed reasons and records nothing" do
      known = failing_step_result(incident).id
      cases = [
        [ { "verdict" => "cosmic_rays", "summary" => "x", "evidence" => [], "proposal" => fix_job_proposal }, "verdict_unknown" ],
        [ { "verdict" => "environment", "summary" => " ", "evidence" => [], "proposal" => fix_job_proposal }, "summary_required" ],
        [ { "verdict" => "environment", "summary" => "x", "evidence" => [] }, "proposal_required" ],
        [ { "verdict" => "inconclusive", "summary" => "x", "evidence" => [], "proposal" => fix_job_proposal }, "proposal_not_allowed" ],
        [ { "verdict" => "environment", "summary" => "x", "evidence" => [], "proposal" => [ fix_job_proposal ] }, "proposal_not_object" ],
        [ { "verdict" => "environment", "summary" => "x", "evidence" => [], "proposal" => { "kind" => "deploy_it" } }, "proposal_kind_unknown" ],
        [ { "verdict" => "environment", "summary" => "x", "evidence" => [], "proposal" => { "kind" => "fix_job", "title" => "t" } }, "proposal_field_invalid" ],
        [ { "verdict" => "environment", "summary" => "x", "evidence" => [], "proposal" => { "kind" => "monitor_change", "reason" => "r" } }, "monitor_change_empty" ],
        [ { "verdict" => "environment", "summary" => "x", "evidence" => [], "proposal" => { "kind" => "rollback", "deploy_event_id" => 0, "reason" => "r" } }, "rollback_deploy_unknown" ],
        [ { "verdict" => "environment", "summary" => "x", "evidence" => [ { "type" => "step_result", "id" => 0 } ], "proposal" => fix_job_proposal }, "evidence_reference_unknown" ],
        [ { "verdict" => "environment", "summary" => "x", "evidence" => [ { "type" => "log_line", "id" => known } ], "proposal" => fix_job_proposal }, "evidence_reference_invalid" ],
        [ { "verdict" => "environment", "summary" => "x", "evidence" => "all of it", "proposal" => fix_job_proposal }, "evidence_not_list" ]
      ]
      cases.each do |arguments, code|
        response, body = submit_investigation(investigation, arguments)

        expect(response.error?).to be(true), code
        expect(body.dig("error", "code")).to eq(code)
      end
      expect(investigation.reload).to have_attributes(state: "running", verdict: nil, proposal: nil)
    end

    it "refuses a rollback of a deploy of another target, and evidence from another run" do
      foreign = Monitors::DeployEvent.create!(target: create_target(name: "elsewhere"), new_revision: "z9", source: "detected", occurred_at: 1.hour.ago)
      elsewhere_result = failing_step_result(open_investigable_incident(investigable_monitor(policy: "alert_only")))

      _, rollback = report_for(investigation, proposal: { "kind" => "rollback", "deploy_event_id" => foreign.id, "reason" => "r" })
      _, evidence = report_for(investigation, evidence: [ { "type" => "step_result", "id" => elsewhere_result.id } ])

      expect(rollback.dig("error", "code")).to eq("rollback_deploy_unknown")
      expect(evidence.dig("error", "code")).to eq("evidence_reference_unknown")
    end

    it "accepts an artifact of the failing run as evidence" do
      artifact = failing_step_result(incident).artifacts.create!(kind: "response_body", content_type: "text/plain", content: "down", byte_size: 4)

      response, = report_for(investigation, evidence: [ { "type" => "artifact", "id" => artifact.id } ])

      expect(response.error?).to be(false)
      expect(investigation.reload.evidence).to eq([ { "type" => "artifact", "id" => artifact.id } ])
    end

    it "reports once: a second report is refused and the first stands" do
      report_for(investigation)

      _, again = report_for(investigation, verdict: "environment")

      expect(again.dig("error", "code")).to eq("investigation_not_running")
      expect(investigation.reload.verdict).to eq("product_regression")
    end

    it "refuses a report after the investigation failed" do
      investigation.record_failure!("job_failed")

      _, body = report_for(investigation)

      expect(body.dig("error", "code")).to eq("investigation_not_running")
    end
  end

  describe "nothing is applied without acceptance" do
    it "files no Job and changes no monitor when the investigation reports" do
      jobs = Job.count
      version = monitor.reload.current_version_id

      report_for(investigation, proposal: { "kind" => "monitor_change", "settings" => { "interval_minutes" => 3 }, "reason" => "r" })

      expect(Job.count).to eq(jobs)
      expect(monitor.reload).to have_attributes(current_version_id: version, interval_minutes: Monitors::Monitor.new.interval_minutes)
    end
  end
end
