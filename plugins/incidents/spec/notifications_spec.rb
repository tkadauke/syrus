require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident notifications", type: :request do
  include ActiveJob::TestHelper
  let!(:admin) { Factories.user(admin: true) }
  let(:lead) { Factories.user(admin: false) }
  let(:reader) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: lead) }
  let(:membership) { RepositoryMembership.create!(repository: repo, user: reader, role: "read") }
  let(:plugin) { PluginRecord.find_by!(name: "incidents") }
  let(:incident) do
    Incidents::Incident.create!(title: "Private outage", level: "L2", impact: "Private region", lead_user_id: lead.id,
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}" }
  let(:preferences) { "/api/v1/app/incident_preferences" }

  before do
    travel_to Time.utc(2026, 3, 6, 17)
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    plugin.update!(enabled: true)
    membership
    Incidents::Responder.create!(incident: incident, user_id: lead.id)
    sign_in_as(lead)
  end

  def tick
    Incidents::NotificationJob.perform_now
  end

  def alerts(user)
    Notification.where(user: user, kind: "incident_activity")
  end

  def respond_to_incident(operation, proposal)
    get path
    revision = response.parsed_body.fetch("incident").fetch("response").fetch("revision")
    post "#{path}/response", params: { operation:, proposal:, rationale: "Private reason", evidence: "Private probe",
      revision:, idempotency_key: SecureRandom.uuid }, as: :json
    expect(response.status).to eq(200), response.body
    response.parsed_body.fetch("request_id")
  end

  def comment
    post "#{path}/timeline", params: { operation: "comment", body: "Private details @user-#{reader.id}" }, as: :json
    expect(response.status).to eq(200), response.body
    response.parsed_body
  end

  it "coalesces responder, subscription and direct events, suppresses the actor and sends only safe text" do
    Incidents::Responder.create!(incident: incident, user_id: reader.id)
    Incidents::Subscription.create!(incident: incident, user_id: reader.id)
    comment
    respond_to_incident("update", { impact: "Private customers" })
    post "#{path}/participants", params: { operation: "handover", target: "user-#{reader.id}", handover_id: 0, reason: "Private shift" }, as: :json
    expect(response.status).to eq(200)
    2.times { tick }
    expect(alerts(lead)).to be_empty
    expect(alerts(reader).sole.target_path).to eq(incident.web_path)
    expect(alerts(reader).sole.body).not_to include("Private")
    travel 2.hours
    tick
    expect(alerts(reader).count).to eq(2)
    expect(alerts(lead)).to be_empty
  end

  it "checks revocation, deleted mentions, preferences and disablement when the tick runs" do
    ref = comment
    post "#{path}/timeline", params: ref.slice("entry_id", "version").merge(operation: "edit", body: "No mention"), as: :json
    expect(response.status).to eq(200)
    tick
    expect(alerts(reader)).to be_empty
    comment
    reader.update!(notification_preferences: { "incident_activity" => false })
    tick
    expect(alerts(reader)).to be_empty
    reader.update!(notification_preferences: { "incident_activity" => true })
    comment
    plugin.update!(enabled: false)
    travel 3.hours
    tick
    expect(alerts(lead)).to be_empty
    expect(alerts(reader)).to be_empty
    membership.destroy!
    plugin.update!(enabled: true)
    tick
    expect(alerts(reader)).to be_empty
    expect(alerts(lead).sole.target_path).to eq(incident.web_path)
  end

  it "drops queued email on disablement and keeps private text out of previews" do
    sign_in_as(reader)
    post preferences, params: { levels: [], repository_ids: [], channels: [ "mail" ] }, as: :json
    expect(response.status).to eq(200)
    sign_in_as(lead)
    comment
    expect { tick }.to have_enqueued_mail(NotificationChannelMailer, :notice)
    expect(alerts(reader).sole.body).not_to include("Private")
    plugin.update!(enabled: false)
    expect { perform_enqueued_jobs(only: ActionMailer::MailDeliveryJob) }.not_to change(ActionMailer::Base.deliveries, :size)
  end

  it "does not duplicate a persisted reminder when broadcast fails and the next tick retries" do
    travel 2.hours
    failed = false
    allow(ActionCable.server).to receive(:broadcast).and_wrap_original do |original, channel, payload, **options|
      if !failed && payload.is_a?(Hash) && payload[:type] == "notification_created"
        failed = true
        raise IOError
      end
      original.call(channel, payload, **options)
    end
    expect { tick }.to raise_error(IOError)
    travel 1.minute
    tick
    expect(alerts(lead).sole.target_path).to eq(incident.web_path)
  end

  it "requires opt-in and both selected criteria, and rejects inaccessible repositories" do
    respond_to_incident("update", { impact: "New impact" })
    tick
    expect(alerts(reader)).to be_empty
    sign_in_as(reader)
    choices = { levels: [ "L1" ], channels: [ "mail" ], repository_ids: [ repo.id ] }
    post preferences, params: choices.merge(repository_ids: [ Factories.repository(user: admin).id ]), as: :json
    expect(response.status).to eq(422)
    post preferences, params: choices, as: :json
    expect(response.parsed_body).to include(choices.stringify_keys)
    sign_in_as(lead)
    respond_to_incident("update", { impact: "Still L2" })
    tick
    expect(alerts(reader)).to be_empty
    respond_to_incident("update", { level: "L1" })
    expect { tick }.to have_enqueued_mail(NotificationChannelMailer, :notice)
    expect(alerts(reader).sole.body).not_to include("Private")
    expect { perform_enqueued_jobs(only: ActionMailer::MailDeliveryJob) }.to change(ActionMailer::Base.deliveries, :size).by(1)
    expect(ActionMailer::Base.deliveries.last.encoded).not_to include("Private")
    comment
    expect { tick }.to have_enqueued_mail(NotificationChannelMailer, :notice)
    membership.destroy!
    expect { perform_enqueued_jobs(only: ActionMailer::MailDeliveryJob) }.not_to change(ActionMailer::Base.deliveries, :size)
  end

  %w[L1 L2 L3 L4].zip([ 30, 120, nil, nil ]).each do |level, minutes|
    it "uses the #{level} update deadline without automatic transitions" do
      incident.update_columns(level: level, objective: "Exercise")
      state = incident.decision_state
      travel (minutes || 1.day.in_minutes).minutes - 1.second
      tick
      expect(alerts(lead)).to be_empty
      travel 1.second
      2.times { tick }
      expect(alerts(lead).count).to eq(minutes ? 1 : 0)
      expect(incident.reload.decision_state).to eq(state)
      expect(incident.level).to eq(level)
    end
  end

  it "sends a scheduled L3 reminder even after a partial update" do
    incident.update!(level: "L3")
    respond_to_incident("update", { next_update: 1.hour.from_now.iso8601 })
    travel 45.minutes
    respond_to_incident("update", { summary: "Still investigating" })
    tick
    expect(alerts(lead)).to be_empty
    travel 15.minutes
    tick
    expect(alerts(lead).sole.target_path).to eq(incident.web_path)
  end

  it "honors a scheduled offset ahead of the configured interval and restarts after clearing it" do
    plugin.update!(config: { "settings" => { "l2_minutes" => 5 } })
    respond_to_incident("update", { next_update: "2026-03-06T13:00:00-05:00" })
    travel 59.minutes
    tick
    expect(alerts(lead)).to be_empty
    travel 1.minute
    tick
    expect(alerts(lead).count).to eq(1)
    respond_to_incident("update", { next_update: "" })
    travel 5.minutes
    tick
    expect(alerts(lead).count).to eq(2)
  end

  { "L1" => 10, "L2" => 10, "L3" => 17 }.each do |level, day|
    it "stops response reminders on resolution and counts #{level} weekdays across daylight saving" do
      lead.update!(time_zone: "America/New_York")
      incident.update!(level: level)
      id = respond_to_incident("resolve", { verification: "Replayed", risks: "None", impact_ended_at: Time.current.iso8601 })
      url = "/api/v1/app/incident_decisions/#{id}"
      get url
      revision = response.parsed_body.fetch("decision").fetch("revision")
      post "#{url}/decide", params: { revision:, outcome: "accepted" }, as: :json
      expect(response.status).to eq(200)
      travel_to Time.utc(2026, 3, day, 15, 59)
      tick
      expect(alerts(lead)).to be_empty
      travel 1.minute
      2.times { tick }
      expect(alerts(lead).sole.target_path).to eq(incident.web_path)
      expect(incident.reload.decision_state).to eq("resolved")
    end
  end

  it "limits pending approval requests to responders and sends confirmed milestones to subscribers" do
    approver = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: approver, role: "read")
    Incidents::Responder.create!(incident: incident, user_id: approver.id)
    Incidents::Subscription.create!(incident: incident, user_id: reader.id)
    id = respond_to_incident("resolve", { verification: "Checked", risks: "None", impact_ended_at: Time.current.iso8601 })
    tick
    expect(alerts(approver).sole.target_path).to eq(incident.web_path)
    expect(alerts(reader)).to be_empty
    url = "/api/v1/app/incident_decisions/#{id}"
    get url
    post "#{url}/decide", params: { revision: response.parsed_body.dig("decision", "revision"), outcome: "accepted" }, as: :json
    expect(response.status).to eq(200)
    tick
    expect(alerts(reader).sole.target_path).to eq(incident.web_path)
    expect(alerts(lead)).to be_empty
  end

  it "sends an assignment only while the recipient can read the linked Job" do
    Incidents::Responder.create!(incident: incident, user_id: reader.id)
    other = Factories.repository(user: lead)
    [ other, repo ].each do |repository|
      job = Factories.job_record(repository: repository)
      post "#{path}/work", params: { target_type: "job", target_ref: job.id.to_s, relationship: "prevents" }, as: :json
      post "#{path}/work/disposition", params: { link_id: response.parsed_body.fetch("id"), disposition: "track",
        due_on: "2026-03-09", owner_user_id: reader.id }, as: :json
      expect(response.status).to eq(200), response.body
      tick
      expect(alerts(reader)).to be_empty if repository == other
    end
    expect(alerts(reader).sole.target_path).to eq(incident.web_path)
  end

  it "digests only outstanding visible work once per owner-local date" do
    lead.update!(time_zone: "Asia/Tokyo")
    jobs = Array.new(2) { Factories.job_record(repository: repo) }
    jobs.each do |job|
      post "#{path}/work", params: { target_type: "job", target_ref: job.id.to_s, relationship: "prevents" }, as: :json
      post "#{path}/work/disposition", params: { link_id: response.parsed_body.fetch("id"), disposition: "track",
        due_on: "2026-03-06", owner_user_id: lead.id }, as: :json
      expect(response.status).to eq(200), response.body
    end
    2.times { tick }
    digests = alerts(lead).where(target_path: "/incidents?overdue=1")
    expect(digests.sole.body).to include("2")
    get "/api/v1/app/incidents", params: { overdue: "1" }
    expect(response.parsed_body.fetch("incidents").sole).to include("display_id" => incident.display_id, "overdue" => 2)
    jobs.first.update_columns(state: "closed", closure_reason: "pr_merged")
    travel 1.day
    tick
    expect(digests.reload.order(:id).last.body).to include("1")
    jobs.last.update_columns(state: "closed", closure_reason: "emergency_landed")
    travel 1.day
    tick
    expect(digests.reload.size).to eq(2)
  end
end
