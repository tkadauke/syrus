require "rails_helper"
require_relative "../../../../support/monitor_definitions"
require_relative "../../../../support/monitor_runs"
require_relative "../../../../support/monitor_ui"
require_relative "../../../../support/monitor_investigations"

RSpec.describe "Monitor failure compatibility", :monitors, type: :request do
  let(:admin) { Factories.user(admin: true) }
  let(:monitor) { investigated_monitor(alert_policy: "alert_only") }
  let(:failure) { incident_for(monitor) }
  let(:base) { "/api/v1/app/monitors" }
  let(:path) { "#{base}/#{monitor.id}/failures/#{failure.id}" }

  before do
    enable_monitors_plugin
    sign_in_as(admin)
  end

  it "opens and reads a failure from saved alert links with Incidents disabled" do
    PluginRecord.find_or_create_by!(name: "incidents").update!(enabled: false, disableable: true)
    confirm_failure(monitor)
    expect(Notification.where(kind: "monitor_incident_opened", user: admin).sole.target_path).to eq("/monitors/failures")

    %w[/monitors/failures /monitors/incidents /admin/monitors/incidents].each do |link|
      get link
      expect(response).to have_http_status(:ok)
    end
    get "#{base}/failures"
    expect(response.parsed_body.fetch("open").sole.fetch("id")).to eq(Monitors::Failure.sole.id)
  end

  it "includes an explicitly linked historical failure only on its own monitor" do
    2.times { failure.record_pass! }
    Monitors::MonitorFailures::PAST_LIMIT.times { failure.dup.save! }
    get "#{base}/#{monitor.id}"
    expect(response.parsed_body.dig("failures", "past").pluck("id")).not_to include(failure.id)
    get "#{base}/#{monitor.id}", params: { failure_id: "0#{failure.id}" }
    expect(response.parsed_body.dig("failures", "past").pluck("id")).not_to include(failure.id)
    get "#{base}/#{monitor.id}", params: { failure_id: failure.id }
    expect(response.parsed_body.dig("failures", "past").pluck("id").count(failure.id)).to eq(1)
    other = investigated_monitor(alert_policy: "alert_only")
    get "#{base}/#{other.id}", params: { failure_id: failure.id }
    expect(response.parsed_body.dig("failures", "past")).to be_empty
  end

  it "connects multiple failures and projects only opted-in recovery without resolving the incident" do
    PluginRecord.find_or_create_by!(name: "incidents").update!(enabled: true, disableable: true)
    first = failure
    sign_in_as(investigation_owner)
    second = incident_for(investigated_monitor(alert_policy: "alert_only"))
    timeout = incident_for(monitor, outcome: "timeout")
    intake = "/api/v1/app/incident_decisions"
    draft = { from: "failure", ref: first.id.to_s, evidence: "Checks failed", rationale: "Investigate", idempotency_key: "failures",
      proposal: { title: "Slow site", level: "L2", impact: "Timeout", repository_ids: [ investigation_repository.id ] } }
    post "#{intake}/preview", params: draft, as: :json
    expect(response.status).to eq(200), response.body
    post "#{intake}/file", params: draft.merge(revision: response.parsed_body.fetch("revision")), as: :json
    id = response.parsed_body.fetch("event").fetch("result_incident_id")
    incident = "/api/v1/app/incidents/#{id}"
    attrs = { target_type: "failure", target_ref: second.id.to_s }
    post "#{incident}/work", params: attrs.merge(relationship: "detected", show_recovery: true), as: :json
    expect(response.status).to eq(200), response.body
    get "/api/v1/app/incident_backlinks", params: attrs
    expect(response.body).to include("Slow site")
    post "#{incident}/work", params: attrs.merge(target_ref: timeout.id.to_s, relationship: "detected"), as: :json
    expect(response.status).to eq(200), response.body
    [ first, second ].each { |row| 2.times { row.record_pass! } }
    reads = []
    capture = lambda do |event|
      table = event.payload[:sql][/FROM ["`]?(monitors_incidents|monitors_monitors|monitors_targets)\b/i, 1]
      reads << table if table
    end
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { get "#{incident}/work" }
    expect(reads).to contain_exactly("monitors_incidents", "monitors_monitors", "monitors_targets")
    links = response.parsed_body.fetch("links").index_by { |row| row["target_ref"] }
    expect(links.keys).to contain_exactly(first.id.to_s, second.id.to_s, timeout.id.to_s)
    expect(links[first.id.to_s]["target"]["title"]).to eq("##{first.id} · #{monitor.name} · health · assertion failed")
    expect(links[timeout.id.to_s]["target"]["title"]).to eq("##{timeout.id} · #{monitor.name} · health · timed out")
    expect(links[first.id.to_s]["target"]).not_to have_key("recovered_at")
    expect(links[second.id.to_s]["target"]["recovered_at"]).to eq(second.closed_at.iso8601)
    get incident
    expect(response.parsed_body.dig("incident", "response", "state")).to eq("active")
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    get "#{incident}/work"
    expect(response.parsed_body.fetch("links")).to be_empty
    expect(response.body).not_to include(monitor.name)
  end

  it "keeps both routes behind the plugin gate" do
    failure
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    %w[failures incidents].each do |collection|
      get "#{base}/#{collection}"
      expect(response).to have_http_status(:not_found)
      post "#{base}/#{monitor.id}/#{collection}/#{failure.id}/investigate"
      expect(response).to have_http_status(:not_found)
    end
    expect(failure.reload.investigation).to be_nil
  end

  it "reads populated legacy storage and leaves the same rows readable after rollback" do
    # Independent readers use only the table and column names known to old workers.
    old_failures = Class.new(Syrus::Host::Record) { self.table_name = "monitors_incidents" }
    old_investigations = Class.new(Syrus::Host::Record) { self.table_name = "monitors_investigations" }
    run = finish_run(monitor, "timeout")
    time = 1.hour.ago.change(usec: 0)
    old = old_failures.create!(monitor_id: monitor.id, first_run_id: run.id, last_run_id: run.id,
      fingerprint: "health:timeout", open_fingerprint: "health:timeout", step_id: "health", outcome_code: "timeout",
      opened_at: time, last_failure_at: time, acknowledged_at: time, acknowledged_by_id: admin.id, acknowledgement_reason: "known")
    link = old_investigations.create!(incident_id: old.id)

    current = monitor.failures.sole
    expect(current).to be_a(Monitors::Failure)
    expect(current.attributes).to eq(old.reload.attributes)
    expect(current.investigation).to have_attributes(id: link.id, failure_id: old.id, failure: current)
    expect(Monitors::Incident).to equal(Monitors::Failure)
    expect(GlobalID::Locator.locate(current.to_gid.to_s.sub("Monitors::Failure", "Monitors::Incident"))).to eq(current)
    expect { current.dup.save! }.to raise_error(ActiveRecord::RecordNotUnique)
    expect { Monitors::Investigation.create!(failure: current) }.to raise_error(ActiveRecord::RecordInvalid)

    get "#{base}/failures"
    entry = response.parsed_body.fetch("acknowledged").sole
    expect(entry).to include("id" => old.id, "failure_id" => old.id, "acknowledgement_reason" => "known")
    expect(entry["investigation"]).to include("failure_id" => old.id, "id" => link.id)
    get "#{base}/incidents"
    expect(response.parsed_body.fetch("acknowledged").sole).to eq(entry)

    root = finish_run(monitor, "timeout")
    finish_repeat(root, "passed")
    expect(current.reload.consecutive_passes).to eq(0)
    expect(monitor.reload.flake_count).to eq(1)
    finish_run(monitor, "passed")
    expect(old.reload.state).to eq("open")
    finish_run(monitor, "passed")
    expect(old.reload).to have_attributes(state: "closed", open_fingerprint: nil, acknowledged_at: time, fingerprint: "health:timeout")
    expect(link.reload.incident_id).to eq(old.id)
    expect(old_failures.count).to eq(1)
  end

  it "returns both response spellings and acknowledges the same failure only once" do
    post "#{path}/acknowledge", params: { reason: "seen", incident_id: failure.id }, as: :json
    data = response.parsed_body
    expect(data.fetch("failure")).to eq(data.fetch("incident"))
    expect(data["failure"]).to include("failure_id" => failure.id, "acknowledged_by_id" => admin.id)
    get "#{base}/#{monitor.id}"
    expect(response.parsed_body.fetch("failures")).to eq(response.parsed_body.fetch("incidents"))
    post "#{path.sub('failures', 'incidents')}/acknowledge", params: { reason: "again" }, as: :json
    expect(response.parsed_body.dig("error", "code")).to eq("incident_already_acknowledged")
  end

  it "rejects conflicting path, query and body IDs before changing either record" do
    post "#{path}/acknowledge?failure_id=#{failure.id + 1}", params: { reason: "seen", failure_id: failure.id }, as: :json
    expect(response.parsed_body.dig("error", "code")).to eq("failure_id_conflict")
    post "#{path}/investigate", params: { incident_id: failure.id + 1 }, as: :json
    expect(response.parsed_body.dig("error", "code")).to eq("failure_id_conflict")
    expect(failure.reload).not_to be_acknowledged
    expect(failure.investigation).to be_nil
  end

  %w[failures incidents].each do |collection|
    context "with the #{collection} routes" do
      let(:member) { Factories.user(admin: false) }
      let(:endpoint) { "#{base}/#{monitor.id}/#{collection}/#{failure.id}" }

      before { sign_in_as(member) }

      it "allows acknowledgement but refuses to launch a Job without repository access" do
        post "#{endpoint}/acknowledge", params: { reason: "seen" }, as: :json
        expect(failure.reload.acknowledged_by_id).to eq(member.id)
        expect { post "#{endpoint}/investigate" }.not_to change(Job, :count)
        expect(response).to have_http_status(:forbidden)
        expect(failure.reload.investigation).to be_nil
      end

      it "keeps a proposal pending until a repository writer rejects it" do
        investigation = Monitors::Investigations::Starter.new.start(failure, started_by: "operator").value
        expect(report(investigation)).to be_ok

        post "#{endpoint}/investigation/reject"
        expect(response).to have_http_status(:forbidden)
        expect(investigation.reload).to have_attributes(decision: "pending", decided_by_id: nil, decided_at: nil)

        investigation_repository.repository_memberships.create!(user: member, role: "write")
        post "#{endpoint}/investigation/reject"
        expect(response).to have_http_status(:ok)
        expect(investigation.reload).to have_attributes(decision: "rejected", decided_by_id: member.id)
      end

      it "blocks both decisions after unlinking, even for a rollback that files no Job" do
        investigation_repository.repository_memberships.create!(user: member, role: "write")
        post "#{endpoint}/investigate"
        investigation = failure.reload.investigation
        deploy = Monitors::DeployEvent.create!(target: monitor.target, old_revision: "rev-1",
          new_revision: "rev-2", source: "detected", occurred_at: 1.hour.ago)
        expect(report(investigation, proposal: { "kind" => "rollback", "deploy_event_id" => deploy.id })).to be_ok
        monitor.target.update!(repository: nil)

        %w[accept reject].each do |decision|
          post "#{endpoint}/investigation/#{decision}"
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body.dig("error", "code")).to eq("target_repository_unlinked")
          expect(investigation.reload).to have_attributes(decision: "pending", decided_by_id: nil, decided_at: nil)
        end
      end

      it "requires write access at both launch and acceptance and leaves a refused proposal pending" do
        membership = investigation_repository.repository_memberships.create!(user: member, role: "write")
        expect { post "#{endpoint}/investigate" }.to change(Job, :count).by(1)
        expect(response).to have_http_status(:ok)
        investigation = failure.reload.investigation
        expect(report(investigation)).to be_ok

        membership.update!(role: "read")
        expect { post "#{endpoint}/investigation/accept" }.not_to change(Job, :count)
        expect(response).to have_http_status(:forbidden)
        expect(investigation.reload).to have_attributes(decision: "pending", fix_job_id: nil)

        membership.update!(role: "write")
        expect { post "#{endpoint}/investigation/accept" }.to change(Job, :count).by(1)
        expect(response).to have_http_status(:ok)
        expect(investigation.reload.decision).to eq("accepted")
        expect(investigation.fix_job.repository).to eq(investigation_repository)
      end
    end
  end

  it "scopes investigations to the monitor and shares one investigation and decision across routes" do
    post "#{base}/#{monitor.id + 1}/failures/#{failure.id}/investigate"
    expect(response).to have_http_status(:not_found)
    post "#{path}/investigate"
    expect(response.parsed_body.dig("failure", "investigation", "failure_id")).to eq(failure.id)
    legacy = path.sub("failures", "incidents")
    post "#{legacy}/investigate"
    expect(response.parsed_body.dig("error", "code")).to eq("investigation_already_started")
    investigation = failure.reload.investigation
    expect(report(investigation)).to be_ok
    post "#{legacy}/investigation/reject"
    expect(response.parsed_body.dig("incident", "investigation", "decision")).to eq("rejected")
    post "#{path}/investigation/accept"
    expect(response.parsed_body.dig("error", "code")).to eq("proposal_already_decided")
  end
end
