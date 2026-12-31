require "rails_helper"
require "support/app_user_broadcasts"

RSpec.describe "API: /api/v1/app/notifications", type: :request do
  include AppUserBroadcasts

  let(:user) { Factories.user }
  let(:other) { Factories.user }

  def parse_body
    JSON.parse(response.body)
  end

  def notification_for(target_user, **attrs)
    Notification.create!({
      user: target_user,
      kind: "job_failed",
      body: "Build failed"
    }.merge(attrs))
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/notifications"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "lists paginated notifications for the current user newest first with unread count" do
    sign_in_as(user)
    job = Factories.job_record(user: user)
    old = notification_for(
      user,
      kind: "pr_merged",
      body: "Merged",
      job: job,
      pr_url: "https://github.com/acme/widgets/pull/7",
      read_at: 1.hour.ago,
      created_at: 2.days.ago
    )
    fresh = notification_for(
      user,
      kind: "chat_mention",
      body: "Maya mentioned you in a chat.",
      target_path: "/chats/12#message-34",
      created_at: 1.hour.ago
    )
    notification_for(other, body: "Not yours", created_at: Time.current)

    get "/api/v1/app/notifications"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["unread_count"]).to eq(1)
    expect(body["notifications"].map { |notification| notification["id"] }).to eq([ fresh.id, old.id ])
    expect(body["notifications"].first).to include(
      "id" => fresh.id,
      "kind" => "chat_mention",
      "body" => "Maya mentioned you in a chat.",
      "read_at" => nil,
      "pr_url" => nil,
      "job_id" => nil,
      "job_title" => nil,
      "target_path" => "/chats/12#message-34"
    )
    expect(body["notifications"].first["created_at"]).to be_present
    expect(body["notifications"].second).to include(
      "id" => old.id,
      "kind" => "pr_merged",
      "body" => "Merged",
      "pr_url" => "https://github.com/acme/widgets/pull/7",
      "job_id" => job.id,
      "job_title" => job.title
    )
    expect(body["notifications"].second["read_at"]).to be_present
    expect(body["pagination"]).to include("page" => 1, "per_page" => 20, "total" => 2, "total_pages" => 1)
    expect(response.body).not_to include("Not yours")
  end

  it "filters unread notifications" do
    sign_in_as(user)
    read = notification_for(user, body: "Read", read_at: Time.current)
    unread = notification_for(user, body: "Unread")

    get "/api/v1/app/notifications", params: { unread: "true" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["notifications"].map { |notification| notification["id"] }).to eq([ unread.id ])
    expect(parse_body["unread_count"]).to eq(1)
    expect(parse_body["notifications"].map { |notification| notification["id"] }).not_to include(read.id)
  end

  it "omits pagination and its total count when the caller does not need it" do
    sign_in_as(user)
    notification_for(user)

    get "/api/v1/app/notifications", params: { pagination: "false" }

    expect(response).to have_http_status(:ok)
    expect(parse_body).not_to have_key("pagination")
  end

  it "returns not modified for a matching notification ETag" do
    sign_in_as(user)
    notification_for(user)
    get "/api/v1/app/notifications", params: { pagination: "false" }
    etag = response.headers.fetch("ETag")

    get "/api/v1/app/notifications", params: { pagination: "false" }, headers: { "If-None-Match" => etag }

    expect(response).to have_http_status(:not_modified)
  end

  it "eager-loads notification jobs for job_title serialization" do
    sign_in_as(user)
    job = Factories.job_record(user: user)
    notification_for(user, job: job)

    get "/api/v1/app/notifications"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("notifications", 0, "job_title")).to eq(job.title)
  end

  it "marks all current-user notifications read" do
    sign_in_as(user)
    unread = notification_for(user)
    already_read = notification_for(user, read_at: 1.day.ago)
    foreign = notification_for(other)
    events = user_broadcasts(user) { post "/api/v1/app/notifications/mark_all_read" }

    expect(response).to have_http_status(:ok)
    expect(unread.reload.read_at).to be_present
    expect(already_read.reload.read_at).to be_present
    expect(foreign.reload.read_at).to be_nil
    expect(parse_body["unread_count"]).to eq(0)
    expect(parse_body).to include("v" => ApiVersion::CURRENT)
    expect(events).to include(
      a_hash_including(
        "v" => ApiVersion::CURRENT,
        "type" => "notification_read",
        "unread_count" => 0,
        "payload" => hash_including(
          "notification_ids" => [],
          "all_read" => true,
          "read_at" => be_present
        )
      )
    )
  end

  it "marks one notification read idempotently" do
    sign_in_as(user)
    notification = notification_for(user)
    events = user_broadcasts(user) { patch "/api/v1/app/notifications/#{notification.id}/mark_read" }

    expect(response).to have_http_status(:ok)
    first_read_at = notification.reload.read_at
    expect(first_read_at).to be_present
    expect(parse_body["notification"]).to include("id" => notification.id)
    expect(parse_body["unread_count"]).to eq(0)
    expect(events).to include(
      a_hash_including(
        "v" => ApiVersion::CURRENT,
        "type" => "notification_read",
        "unread_count" => 0,
        "payload" => hash_including(
          "notification_ids" => [ notification.id ],
          "all_read" => false,
          "read_at" => first_read_at.iso8601
        )
      )
    )
    expect(events.pluck("type").count("notification_read")).to eq(1)

    repeated = user_broadcasts(user) do
      travel 5.minutes do
        patch "/api/v1/app/notifications/#{notification.id}/mark_read"
      end
    end

    expect(response).to have_http_status(:ok)
    expect(notification.reload.read_at.to_i).to eq(first_read_at.to_i)
    expect(parse_body["unread_count"]).to eq(0)
    expect(repeated.pluck("type")).not_to include("notification_read")
  end

  it "does not allow marking another user's notification read" do
    sign_in_as(user)
    notification = notification_for(other)

    patch "/api/v1/app/notifications/#{notification.id}/mark_read"

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("not_found")
    expect(notification.reload.read_at).to be_nil
  end

  it "reconciles the badge, marks the opened alert read, and suppresses older alerts in each group" do
    sign_in_as(user)
    job = Factories.job_record(user: user)
    older = notification_for(user, job: job, created_at: 2.minutes.ago)
    newer = notification_for(user, job: job, kind: "job_implemented", body: "Ready", created_at: 1.minute.ago)
    unrelated = notification_for(user, target_path: "/chats/7#message-2")
    foreign = notification_for(other)

    post "/api/v1/app/notifications/reconcile", params: {
      delivered_notification_ids: [ older.id, newer.id, unrelated.id, foreign.id ],
      opened_notification_ids: [ newer.id, unrelated.id, foreign.id ]
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(newer.reload.read_at).to be_present
    expect(unrelated.reload.read_at).to be_present
    expect(older.reload.read_at).to be_nil
    expect(parse_body["actionable_notification_ids"]).to contain_exactly(older.id)
    expect(parse_body["acknowledged_opened_notification_ids"]).to contain_exactly(newer.id, unrelated.id)
    expect(parse_body["unread_count"]).to eq(1)
    expect(foreign.reload.read_at).to be_nil
  end

  it "accepts the legacy scalar opened notification ID" do
    sign_in_as(user)
    notification = notification_for(user)

    post "/api/v1/app/notifications/reconcile", params: {
      delivered_notification_ids: [ notification.id ],
      opened_notification_id: notification.id
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(notification.reload.read_at).to be_present
    expect(parse_body["acknowledged_opened_notification_ids"]).to eq([ notification.id ])
  end

  it "acknowledges an opened notification that was already read" do
    sign_in_as(user)
    notification = notification_for(user, read_at: 1.minute.ago)

    post "/api/v1/app/notifications/reconcile", params: {
      delivered_notification_ids: [ notification.id ],
      opened_notification_ids: [ notification.id ]
    }, as: :json

    expect(response).to have_http_status(:ok)
    expect(parse_body["acknowledged_opened_notification_ids"]).to eq([ notification.id ])
  end

  it "bounds delivered notification reconciliation" do
    sign_in_as(user)

    post "/api/v1/app/notifications/reconcile", params: {
      delivered_notification_ids: (1..(Api::V1::App::NotificationsController::RECONCILE_LIMIT + 1)).to_a
    }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("too_many_notification_ids")
  end

  it "bounds opened notification reconciliation" do
    sign_in_as(user)

    post "/api/v1/app/notifications/reconcile", params: {
      delivered_notification_ids: [],
      opened_notification_ids: (1..(Api::V1::App::NotificationsController::RECONCILE_LIMIT + 1)).to_a
    }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("too_many_notification_ids")
  end
end

RSpec.describe "API: /api/v1/app/notification_preferences", type: :request do
  let(:user) { Factories.user(notification_preferences: { "job_failed" => false }) }

  def parse_body
    JSON.parse(response.body)
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/notification_preferences"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "returns stored preferences merged with defaults" do
    sign_in_as(user)

    get "/api/v1/app/notification_preferences"

    expect(response).to have_http_status(:ok)
    expect(parse_body["notification_preferences"]).to eq(
      User::NOTIFICATION_PREFERENCES_DEFAULTS.merge("job_failed" => false)
    )
  end

  it "updates a partial preference hash without replacing existing preferences" do
    sign_in_as(user)

    patch "/api/v1/app/notification_preferences", params: {
      notification_preferences: {
        "job_implemented" => false,
        "epic_completed" => true
      }
    }

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Notification preferences updated.")
    expect(parse_body["notification_preferences"]).to include(
      "job_failed" => false,
      "job_implemented" => false,
      "epic_completed" => true
    )
    expect(user.reload.notification_preference_for("pr_merged")).to be(true)
  end

  it "updates approval batching and quiet hours independently of event toggles" do
    sign_in_as(user)

    patch "/api/v1/app/notification_preferences", params: {
      approval_delivery_preferences: {
        enabled: false, batch_minutes: 25, quiet_hours_enabled: true,
        quiet_hours_start: "21:30", quiet_hours_end: "06:15", time_zone: "Eastern Time (US & Canada)"
      }
    }

    expect(response).to have_http_status(:ok)
    expect(parse_body["approval_delivery_preferences"]).to include(
      "enabled" => false, "batch_minutes" => 25, "quiet_hours_enabled" => true,
      "quiet_hours_start" => "21:30", "quiet_hours_end" => "06:15", "time_zone" => "Eastern Time (US & Canada)"
    )
    expect(user.reload.notification_preference_for("job_failed")).to be(false)
  end
end
