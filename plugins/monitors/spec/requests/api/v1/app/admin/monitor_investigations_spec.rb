require "rails_helper"
require_relative "../../../../../support/monitor_definitions"
require_relative "../../../../../support/monitor_runs"
require_relative "../../../../../support/monitor_ui"
require_relative "../../../../../support/monitor_investigations"

RSpec.describe "API: investigations of incidents", :monitors, type: :request do
  include ActiveJob::TestHelper

  let!(:admin) { investigation_admin }
  let(:member) { Factories.user(admin: false) }
  let(:monitor) { investigable_monitor(policy: "alert_only") }
  let(:incident) { open_investigable_incident(monitor) }
  let(:base) { "/api/v1/app/admin/monitors/#{monitor.id}/incidents/#{incident.id}" }

  def parse_body = JSON.parse(response.body)

  def post_json(path, params = {}) = post "#{base}#{path}", params: params.to_json, headers: { "CONTENT_TYPE" => "application/json" }

  before { enable_monitors_plugin }

  it "shows an incident without an investigation as one that can be investigated" do
    incident
    sign_in_as(admin)

    get "/api/v1/app/monitors/incidents"

    expect(parse_body.fetch("open").sole).to include("investigation" => nil, "can_investigate" => true)
  end

  it "starts the investigation from the incident, once" do
    sign_in_as(admin)

    post_json("/investigate")

    expect(response).to have_http_status(:ok)
    entry = parse_body.fetch("incident")
    expect(entry["investigation"]).to include("state" => "running", "started_by" => "operator", "job_id" => be_present, "verdict" => nil)
    expect(entry["can_investigate"]).to be(false)

    post_json("/investigate")

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("investigation_exists")
    expect(Monitors::Investigation.count).to eq(1)
  end

  it "refuses a target without a repository, and an unknown incident" do
    monitor.target.update!(repository_id: nil)
    sign_in_as(admin)

    post_json("/investigate")
    expect(parse_body.dig("error", "code")).to eq("target_repository_missing")

    post "/api/v1/app/admin/monitors/#{monitor.id}/incidents/0/investigate"
    expect(response).to have_http_status(:not_found)
  end

  it "refuses a non-administrator" do
    incident
    sign_in_as(member)

    post_json("/investigate")

    expect(response).to have_http_status(:forbidden)
    expect(Monitors::Investigation.count).to eq(0)
  end

  describe "with a reported proposal" do
    let!(:investigation) { start_investigation(incident) }

    before do
      report_for(investigation)
      sign_in_as(admin)
    end

    it "shows the verdict, evidence and proposal on the incident" do
      get "/api/v1/app/monitors/incidents"

      shown = parse_body.fetch("open").sole.fetch("investigation")
      expect(shown).to include("state" => "reported", "verdict" => "product_regression", "proposal_state" => "proposed", "needs_decision" => false)
      expect(shown["proposal"]).to include("kind" => "fix_job", "title" => "Fix the health check")
      expect(shown["evidence"]).to eq([ { "type" => "step_result", "id" => failing_step_result(incident).id } ])
    end

    it "files the fix Job when the operator accepts" do
      expect { post_json("/investigation/accept") }.to change(Job, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("incident", "investigation")).to include("proposal_state" => "accepted", "filed_job_id" => be_present)
    end

    it "records the rejection with its reason and files nothing" do
      expect { post_json("/investigation/reject", reason: "Known issue") }.not_to change(Job, :count)

      expect(parse_body.dig("incident", "investigation")).to include("proposal_state" => "rejected", "proposal_decision_reason" => "Known issue")
    end

    it "refuses a second decision" do
      post_json("/investigation/reject")
      post_json("/investigation/accept")

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("proposal_already_decided")
    end

    it "refuses a non-administrator" do
      sign_in_as(member)

      post_json("/investigation/accept")

      expect(response).to have_http_status(:forbidden)
      expect(investigation.reload.proposal_state).to eq("proposed")
    end
  end

  it "has no investigation to decide on an incident that was never investigated" do
    sign_in_as(admin)

    post_json("/investigation/accept")

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("investigation_unknown")
  end

  it "shows an escalated investigation as needing the operator's decision" do
    investigation = start_investigation(incident)
    report_for(investigation, verdict: "inconclusive", proposal: nil)
    sign_in_as(admin)

    get "/api/v1/app/monitors/incidents"

    expect(parse_body.fetch("open").sole.fetch("investigation")).to include("verdict" => "inconclusive", "needs_decision" => true, "escalation_reason" => "inconclusive", "proposal" => nil)
  end
end
