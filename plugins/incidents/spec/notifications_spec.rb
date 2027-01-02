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

  it "publishes localized settings search destinations" do
    get "/api/v1/app/sidebar_pages"
    expect(response).to have_http_status(:ok)
    page = response.parsed_body.fetch("pages").find { |item| item["id"] == "incidents.index" }
    expect(page.fetch("notification_settings").pluck("id")).to contain_exactly("incident-title", "incident-levels", "incident-repositories", "incident-channels")
  end

  it "offers the subscription panel in notification settings only while enabled" do
    panel = include("component" => "incidents/NotificationOptions")
    get "/api/v1/app/notification_preferences"
    expect(response.parsed_body.fetch("ui_panels")).to include(panel)

    plugin.update!(enabled: false)
    get "/api/v1/app/notification_preferences"
    expect(response.parsed_body.fetch("ui_panels")).not_to include(panel)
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

  def fail_first_broadcast
    failed = false
    allow(ActionCable.server).to receive(:broadcast).and_wrap_original do |original, channel, payload, **options|
      if !failed && payload.is_a?(Hash) && payload[:type] == "notification_created"
        failed = true
        raise IOError
      end
      original.call(channel, payload, **options)
    end
  end

  def set_mail(enabled, recipient = reader)
    sign_in_as(recipient)
    post preferences, params: { levels: [], repository_ids: [], channels: enabled ? [ "mail" ] : [] }, as: :json
    expect(response.status).to eq(200)
    sign_in_as(lead)
  end

  def register_push(recipient)
    device = MobileDevice.register!(user: recipient, session: nil, attributes: { token: "ab" * 32, bundle_id: "dev.syrus.app" })
    client = instance_double(Apns::Client, configured?: true)
    allow(MobileDevices::PushDelivery).to receive(:client).and_return(client)
    allow(client).to receive(:deliver).and_return(double(success?: true))
    device
  end

  def accept_decision(id)
    url = "/api/v1/app/incident_decisions/#{id}"
    get url
    revision = response.parsed_body.fetch("decision").fetch("revision")
    post "#{url}/decide", params: { revision:, outcome: "accepted" }, as: :json
    expect(response.status).to eq(200), response.body
  end

  def resolve_incident
    accept_decision(respond_to_incident("resolve", { verification: "Replayed", risks: "None", impact_ended_at: Time.current.iso8601 }))
  end

  def deliver_queued
    perform_enqueued_jobs(only: [ ActionMailer::MailDeliveryJob, MobilePushDeliveryJob ])
  end

  def queue_lead_reminder
    set_mail(true, lead)
    device = register_push(lead)
    expect { tick }.to have_enqueued_mail(NotificationChannelMailer, :notice).and have_enqueued_job(MobilePushDeliveryJob)
    device
  end

  def expect_suppressed(device)
    expect { deliver_queued }.not_to change(ActionMailer::Base.deliveries, :size)
    expect(device.reload.last_delivered_at).to be_nil
  end

  it "sends the queued update while the same lead and deadline remain current" do
    travel 2.hours
    device = queue_lead_reminder
    travel 1.minute
    expect { deliver_queued }.to change(ActionMailer::Base.deliveries, :size).by(1)
    expect(device.reload.last_delivered_at).to be_present
  end

  it "withdraws queued update alerts on resolution" do
    travel 2.hours
    device = queue_lead_reminder
    resolve_incident
    expect_suppressed(device)
  end

  it "withdraws queued update alerts after the lead hands over but retains access" do
    Incidents::Responder.create!(incident: incident, user_id: reader.id)
    travel 2.hours
    device = queue_lead_reminder
    post "#{path}/participants", params: { operation: "handover", target: "user-#{reader.id}", handover_id: 0, reason: "Shift" }, as: :json
    expect(response.status).to eq(200)
    expect_suppressed(device)
  end

  it "drops an obsolete deadline even when the replacement is also due" do
    travel 2.hours
    device = queue_lead_reminder
    respond_to_incident("update", { next_update: 1.hour.from_now.iso8601 })
    travel 1.hour
    expect_suppressed(device)
    tick
    expect { deliver_queued }.to change(ActionMailer::Base.deliveries, :size).by(1)
    expect(device.reload.last_delivered_at).to be_present
  end

  it "withdraws queued review reminders after human sign-off" do
    incident.update!(level: "L3")
    resolve_incident
    travel 12.days
    device = queue_lead_reminder
    post "#{path}/work/disposition", params: { disposition: "no_action", rationale: "Already fixed" }, as: :json
    item = response.parsed_body.fetch("id")
    url = "#{path}/review"
    args = lambda do
      get url
      { revision: response.parsed_body.fetch("revision"), rationale: "Review", evidence: "Trace", idempotency_key: SecureRandom.uuid }
    end
    post url, params: { payload: args.call.merge(fields: { lesson: "Test recovery" }) }, as: :json
    draft = response.parsed_body.fetch("request_id")
    post "#{url}/request", params: { payload: args.call.merge(review_revision: draft, follow_up_id: item) }, as: :json
    accept_decision(response.parsed_body.fetch("request_id"))
    expect(incident.reload.decision_state).to eq("reviewed")
    expect_suppressed(device)
  end

  it "deduplicates a failed batch when the recipient loses the first repository" do
    set_mail(true)
    other = Factories.repository(user: lead)
    incident.incident_repositories.create!(repository: other)
    RepositoryMembership.create!(repository: other, user: reader, role: "read")
    comment
    fail_first_broadcast
    expect { tick }.to raise_error(IOError)
    membership.destroy!
    travel 1.minute
    tick
    expect(alerts(reader).sole.target_path).to eq(incident.web_path)
    expect { deliver_queued }.to change(ActionMailer::Base.deliveries, :size).by(1)
  end

  it "authorizes digest mail and push in bulk across overdue incidents" do
    set_mail(true, lead)
    device = register_push(lead)
    incident.update!(level: "L3")
    counts = [ 1, 5 ].map do |size|
      size.times do
        record = Incidents::Incident.create!(title: SecureRandom.uuid, level: "L3", impact: "Slow", lead_user_id: lead.id,
          incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
        Incidents::Responder.create!(incident: record, user_id: lead.id)
        job = Factories.job_record(repository: repo)
        url = "/api/v1/app/incidents/#{record.display_id}/work"
        post url, params: { target_type: "job", target_ref: job.id.to_s, relationship: "prevents" }, as: :json
        post "#{url}/disposition", params: { link_id: response.parsed_body.fetch("id"), disposition: "track",
          due_on: Date.yesterday.iso8601, owner_user_id: lead.id }, as: :json
        expect(response.status).to eq(200), response.body
      end
      tick
      count = select_count do
        expect { deliver_queued }.to change(ActionMailer::Base.deliveries, :size).by(1)
      end
      expect(device.reload.last_delivered_at).to eq(Time.current)
      travel 1.day
      count
    end
    expect(counts.last).to be <= counts.first
  end

  it "does not duplicate a persisted reminder when broadcast fails and the next tick retries" do
    travel 2.hours
    fail_first_broadcast
    expect { tick }.to raise_error(IOError)
    travel 1.minute
    tick
    expect(alerts(lead).sole.target_path).to eq(incident.web_path)
  end

  it "keeps a new mention distinct from a failed batch and hands off both messages once" do
    set_mail(true)
    comment
    fail_first_broadcast
    expect { tick }.to raise_error(IOError)
    expect(alerts(reader).sole.target_path).to eq(incident.web_path)
    travel 1.minute
    comment
    2.times { tick }
    expect(alerts(reader).count).to eq(2)
    expect { perform_enqueued_jobs(only: ActionMailer::MailDeliveryJob) }.to change(ActionMailer::Base.deliveries, :size).by(2)
    expect(ActionMailer::Base.deliveries.last(2).map(&:to)).to all(eq([ reader.email_address ]))
  end

  it "drops queued mail when the recipient removes only that channel" do
    set_mail(true)
    comment
    expect { tick }.to have_enqueued_mail(NotificationChannelMailer, :notice)
    set_mail(false)
    expect { perform_enqueued_jobs(only: ActionMailer::MailDeliveryJob) }.not_to change(ActionMailer::Base.deliveries, :size)
  end

  it "rechecks linked work for queued assignment and digest mail and push while the incident remains readable" do
    set_mail(true)
    Incidents::Responder.create!(incident: incident, user_id: reader.id)
    other = Factories.repository(user: lead)
    grant = RepositoryMembership.create!(repository: other, user: reader, role: "read")
    job = Factories.job_record(repository: other)
    post "#{path}/work", params: { target_type: "job", target_ref: job.id.to_s, relationship: "prevents" }, as: :json
    post "#{path}/work/disposition", params: { link_id: response.parsed_body.fetch("id"), disposition: "track",
      due_on: "2026-03-05", owner_user_id: reader.id }, as: :json
    expect(response.status).to eq(200)
    device = register_push(reader)
    expect { tick }.to have_enqueued_mail(NotificationChannelMailer, :notice).twice.and have_enqueued_job(MobilePushDeliveryJob).twice
    expect(alerts(reader).pluck(:target_path)).to contain_exactly(incident.web_path, "/incidents?overdue=1")
    grant.destroy!
    expect(Incidents::Policy.new(reader).find!(incident.display_id)).to eq(incident)
    expect { perform_enqueued_jobs(only: [ ActionMailer::MailDeliveryJob, MobilePushDeliveryJob ]) }
      .not_to change(ActionMailer::Base.deliveries, :size)
    expect(device.reload.last_delivered_at).to be_nil
    comment
    tick
    perform_enqueued_jobs(only: MobilePushDeliveryJob)
    expect(device.reload.last_delivered_at).to be_present
  end

  def select_count(pattern = /\ASELECT/i)
    queries = []
    capture = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(pattern) }
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { yield }
    queries.size
  end

  it "batches repository access reads for matching milestone recipients" do
    watchers = []
    counts = [ 1, 5 ].map do |size|
      size.times do
        user = Factories.user(admin: false)
        RepositoryMembership.create!(repository: repo, user: user, role: "read")
        Incidents::Preference.create!(user_id: user.id, levels: [ "L2" ], repository_ids: [ repo.id ], channels: [])
        watchers << user.id
      end
      respond_to_incident("update", { impact: SecureRandom.uuid })
      previous = Notification.maximum(:id) || 0
      reads = select_count(/\ASELECT.*\b(?:repositories|repository_memberships|incident_repositories)\b/i) { tick }
      expect(Notification.where(target_path: incident.web_path).where("id > ?", previous).pluck(:user_id)).to match_array(watchers)
      reads
    end
    expect(counts.last).to be <= counts.first
  end

  it "delivers a precise deadline once without blocking another owner's daily digest" do
    Incidents::Responder.create!(incident: incident, user_id: reader.id)
    job = Factories.job_record(repository: repo)
    post "#{path}/work", params: { target_type: "job", target_ref: job.id.to_s, relationship: "prevents" }, as: :json
    post "#{path}/work/disposition", params: { link_id: response.parsed_body.fetch("id"), disposition: "track",
      due_on: Date.yesterday.iso8601, owner_user_id: reader.id }, as: :json
    expect(response.status).to eq(200), response.body
    respond_to_incident("update", { next_update: "#{Time.current.utc.strftime("%FT%T")}.#{"1" * 100}Z" })
    travel 1.minute
    2.times { tick }
    expect(alerts(lead).sole.target_path).to eq(incident.web_path)
    expect(alerts(reader).where(target_path: "/incidents?overdue=1").sole).to be_present
  end

  it "distinguishes precise replacement deadlines during retries and queued delivery" do
    fraction = "1" * 99
    prefix = "#{Time.current.utc.strftime("%FT%T")}.#{fraction}"
    respond_to_incident("update", { next_update: "#{prefix}1Z" })
    travel 1.minute
    device = queue_lead_reminder
    first = alerts(lead).sole
    expect(first.dedupe_key.bytesize).to be <= 191

    respond_to_incident("update", { next_update: "#{prefix}2Z" })
    expect_suppressed(device)
    2.times { tick }
    replacement = alerts(lead).where.not(id: first.id).sole
    expect(replacement.dedupe_key).not_to eq(first.dedupe_key)
    expect { deliver_queued }.to change(ActionMailer::Base.deliveries, :size).by(1)
    expect(device.reload.last_delivered_at).to be_present

    # Expiring the notification must leave the reminder receipt effective.
    replacement.destroy!
    travel 1.minute
    expect { tick }.not_to change { alerts(lead).count }
  end

  def queue_approval
    set_mail(true)
    device = register_push(reader)
    Incidents::Responder.create!(incident: incident, user_id: reader.id)
    target = Factories.repository(user: lead)
    grant = RepositoryMembership.create!(repository: target, user: reader, role: "write")
    post "/api/v1/app/incident_decisions", params: { operation: "expand_audience", incident_id: incident.id,
      rationale: "Shared service", evidence: "Metrics", idempotency_key: SecureRandom.uuid,
      proposal: { repository_id: target.id } }, as: :json
    id = response.parsed_body.fetch("decision").fetch("id")
    expect { tick }.to have_enqueued_mail(NotificationChannelMailer, :notice).and have_enqueued_job(MobilePushDeliveryJob)
    [ device, grant, id ]
  end

  it "delivers pending approvals to eligible responders" do
    device, = queue_approval
    expect { deliver_queued }.to change(ActionMailer::Base.deliveries, :size).by(1)
    expect(device.reload.last_delivered_at).to be_present
  end

  it "drops queued approvals after target access is revoked" do
    device, grant = queue_approval
    grant.destroy!
    expect(Incidents::Policy.new(reader).find!(incident.display_id)).to eq(incident)
    expect_suppressed(device)
  end

  it "drops queued approvals when the target becomes read-only" do
    device, grant = queue_approval
    grant.update_role!("read")
    expect_suppressed(device)
  end

  it "drops queued approvals when the responder leaves" do
    device, = queue_approval
    sign_in_as(reader)
    post "#{path}/participants", params: { operation: "leave" }, as: :json
    expect(response.status).to eq(200), response.body
    expect_suppressed(device)
  end

  it "drops queued approvals once the request has been decided" do
    device, _, id = queue_approval
    accept_decision(id)
    expect_suppressed(device)
  end

  it "batches previously delivered reminders across incidents and owners" do
    counts = [ 1, 6 ].map do |size|
      records = Array.new(size) do |index|
        Incidents::Incident.create!(title: SecureRandom.uuid, level: "L1", impact: "Slow",
          lead_user_id: index.even? ? lead.id : reader.id,
          incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
      end
      travel 30.minutes
      tick
      expect(Notification.where(target_path: records.map(&:web_path)).pluck(:target_path)).to match_array(records.map(&:web_path))
      select_count { tick }
    end
    expect(counts.last).to be <= counts.first
  end

  it "filters unmatched watchers before delivery and batches policy checks across a burst" do
    Incidents::Responder.create!(incident: incident, user_id: reader.id)
    counts = [ 1, 5 ].map do |size|
      size.times do
        user = Factories.user(admin: false)
        RepositoryMembership.create!(repository: repo, user: user, role: "read")
        Incidents::Preference.create!(user_id: user.id, levels: [ "L1" ], repository_ids: [], channels: [])
        respond_to_incident("update", { impact: SecureRandom.uuid })
      end
      select_count { tick }
    end
    expect(Notification.where(kind: "incident_activity").pluck(:user_id)).to eq([ reader.id, reader.id ])
    expect(counts.last).to be <= counts.first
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
      resolve_incident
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
    get "/api/v1/app/incidents", params: { report: "1", mine: "1", group: "overdue" }
    expect(response.parsed_body.fetch("rows").pluck("job_id")).to match_array(jobs.map(&:id))
    %w[work review].each do |panel|
      get "#{path}/#{panel}"
      overdue = response.parsed_body.fetch("follow_ups").select { |item| item.fetch("overdue") }
      expect(overdue.pluck("job_id")).to match_array(jobs.map(&:id))
    end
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
