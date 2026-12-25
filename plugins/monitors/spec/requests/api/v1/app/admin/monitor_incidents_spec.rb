require "rails_helper"
require_relative "../../../../../support/monitor_definitions"
require_relative "../../../../../support/monitor_runs"
require_relative "../../../../../support/monitor_ui"
require_relative "../../../../../support/monitor_investigations"

RSpec.describe "API: incidents of a monitor", :monitors, type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:member) { Factories.user(admin: false) }
  let(:monitor) { create_monitor_with_version(name: "checkout") }
  let(:base) { "/api/v1/app/admin/monitors/#{monitor.id}" }

  def parse_body = JSON.parse(response.body)

  def acknowledge(incident, reason)
    post "#{base}/incidents/#{incident.id}/acknowledge", params: { reason: reason }.to_json, headers: { "CONTENT_TYPE" => "application/json" }
  end

  before { enable_monitors_plugin }

  it "lists open and past incidents on the monitor page" do
    confirm_failure(monitor)
    confirm_failure(monitor, outcome: "timeout")
    2.times { finish_run(monitor, "passed") }
    confirm_failure(monitor, outcome: "script_error")
    sign_in_as(admin)

    get base

    panel = parse_body.fetch("incidents")
    expect(panel).to include("available" => true)
    expect(panel.fetch("open").map { |incident| incident["outcome_code"] }).to eq([ "script_error" ])
    expect(panel.fetch("past").map { |incident| incident["outcome_code"] }).to contain_exactly("assertion_failed", "timeout")
    expect(panel.fetch("open").sole).to include("state" => "open", "step_id" => "health", "failure_count" => 1, "acknowledged" => false, "close_after_passes" => 2)
    expect(panel.fetch("past").first).to include("state" => "closed", "closed_at" => be_present)
  end

  it "reports a monitor with no incident as having an empty panel" do
    sign_in_as(admin)

    get base

    expect(parse_body.fetch("incidents")).to eq("available" => true, "open" => [], "past" => [])
  end

  it "reports the flake count and the flaky state in the list and on the page" do
    root = finish_run(monitor, "assertion_failed")
    finish_repeat(root, "passed")
    sign_in_as(admin)

    get "/api/v1/app/admin/monitors"
    row = parse_body.fetch("monitors").sole
    get base

    expect(row).to include("state" => "flaky", "flake_count" => 1)
    expect(parse_body.fetch("monitor")).to include("flake_count" => 1)
  end

  describe "POST /monitors/:id/incidents/:incident_id/acknowledge" do
    let!(:incident) do
      confirm_failure(monitor)
      Monitors::Incident.find_by!(monitor_id: monitor.id)
    end

    it "acknowledges an incident with a reason through the rule service" do
      sign_in_as(admin)

      acknowledge(incident, "known upstream outage")

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("incident")).to include("id" => incident.id, "acknowledged" => true, "acknowledgement_reason" => "known upstream outage", "acknowledged_by_id" => admin.id)
      expect(incident.reload).to be_acknowledged
    end

    it "refuses an acknowledgement without a reason with its typed code" do
      sign_in_as(admin)

      acknowledge(incident, "  ")

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("acknowledgement_reason_required")
      expect(incident.reload).not_to be_acknowledged
    end

    it "refuses a second acknowledgement" do
      sign_in_as(admin)
      acknowledge(incident, "first")

      acknowledge(incident, "second")

      expect(parse_body.dig("error", "code")).to eq("incident_already_acknowledged")
    end

    it "does not find the incident of another monitor" do
      other = create_monitor_with_version(name: "other")
      sign_in_as(admin)

      post "/api/v1/app/admin/monitors/#{other.id}/incidents/#{incident.id}/acknowledge", params: { reason: "x" }.to_json, headers: { "CONTENT_TYPE" => "application/json" }

      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code")).to eq("incident_unknown")
    end

    it "is for admins only" do
      sign_in_as(member)

      acknowledge(incident, "x")

      expect(response).to have_http_status(:forbidden)
      expect(incident.reload).not_to be_acknowledged
    end
  end

  describe "investigations" do
    let(:monitor) { investigated_monitor(alert_policy: "alert_only") }
    let(:incident) { incident_for(monitor) }

    def post_json(path) = post "/api/v1/app/admin/monitors/#{monitor.id}/incidents/#{incident.id}/#{path}", headers: { "CONTENT_TYPE" => "application/json" }

    it "starts the incident's one investigation from the incident" do
      sign_in_as(admin)

      post_json("investigate")

      expect(response).to have_http_status(:created)
      investigation = parse_body.dig("incident", "investigation")
      expect(investigation).to include("state" => "started", "started_by" => "operator", "job_id" => be_present)
      expect(parse_body.dig("incident", "can_investigate")).to be(false)
    end

    it "refuses a second start and an unlinked target with typed reasons" do
      sign_in_as(admin)
      post_json("investigate")
      post_json("investigate")
      expect(parse_body.dig("error", "code")).to eq("investigation_already_started")

      unlinked = incident_for(investigated_monitor(target: linked_target(repository: nil), alert_policy: "alert_only"))
      post "/api/v1/app/admin/monitors/#{unlinked.monitor_id}/incidents/#{unlinked.id}/investigate", headers: { "CONTENT_TYPE" => "application/json" }
      expect(parse_body.dig("error", "code")).to eq("target_repository_unlinked")
    end

    it "shows the verdict and proposal on the incident, and files the fix Job on accept" do
      Monitors::Investigations::Starter.new.start(incident, started_by: "operator")
      report(incident.reload.investigation)
      sign_in_as(admin)

      get "/api/v1/app/monitors/incidents"
      shown = parse_body.fetch("open").sole.fetch("investigation")
      expect(shown).to include("verdict" => "product_regression", "can_decide" => true, "decision" => "pending")
      expect(shown["proposal"]).to include("kind" => "fix_job")

      post_json("investigation/accept")

      expect(response).to have_http_status(:ok)
      decided = parse_body.dig("incident", "investigation")
      expect(decided).to include("decision" => "accepted", "can_decide" => false, "fix_job_id" => be_present)
    end

    it "records a rejection and refuses a second decision" do
      Monitors::Investigations::Starter.new.start(incident, started_by: "operator")
      report(incident.reload.investigation)
      sign_in_as(admin)

      post_json("investigation/reject")
      expect(parse_body.dig("incident", "investigation", "decision")).to eq("rejected")

      post_json("investigation/accept")
      expect(parse_body.dig("error", "code")).to eq("proposal_already_decided")
    end

    it "has no investigation to decide before one starts" do
      sign_in_as(admin)

      post_json("investigation/accept")

      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code")).to eq("investigation_unknown")
    end

    it "is for admins only" do
      sign_in_as(member)

      post_json("investigate")

      expect(response).to have_http_status(:forbidden)
      expect(incident.reload.investigation).to be_nil
    end
  end
end
