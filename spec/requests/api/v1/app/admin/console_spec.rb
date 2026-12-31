require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/console", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:non_admin) { Factories.user }

  def parse_body
    JSON.parse(response.body)
  end

  before do
    AppSetting.current.update!(polling_paused: false, runs_paused: false)
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/admin/console"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "403s with a JSON error for non-admin users" do
    sign_in_as(non_admin)

    get "/api/v1/app/admin/console"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "returns current settings and recent actions without loading cache-scope users" do
    sign_in_as(admin)
    AppSetting.current.update!(polling_paused: true, runs_paused: false)
    AdminAction.log!(user: admin, action: :pause_polling, params: { source: "test" })

    get "/api/v1/app/admin/console"

    expect(response).to have_http_status(:ok)
    expect(parse_body["settings"]).to include(
      "polling_paused" => true,
      "runs_paused" => false
    )
    expect(parse_body["settings"].keys).to match_array(AppSettingRegistry.admin_console_keys.map(&:to_s))
    expect(parse_body["users"]).to be_nil

    get "/api/v1/app/admin/console", params: { include_users: true }
    expect(parse_body["users"].first).to include(
      "id" => admin.id,
      "email_address" => admin.email_address
    )
    expect(parse_body["recent_admin_actions"].first).to include(
      "action" => "pause_polling",
      "user_email" => admin.email_address
    )
    expect(parse_body["active_runs"]).to eq(0)
  end

  it "pauses and resumes polling and runs" do
    sign_in_as(admin)

    expect {
      post "/api/v1/app/admin/console/pause_polling"
    }.to change { AppSetting.current.tap(&:reload).polling_paused }.from(false).to(true)
      .and change { AdminAction.where(action: "pause_polling").count }.by(1)
    expect(parse_body.dig("settings", "polling_paused")).to be true
    expect(parse_body).to include("v" => 1, "active_runs" => 0, "ok" => true)
    expect(parse_body).not_to include("users", "recent_admin_actions")

    expect {
      post "/api/v1/app/admin/console/unpause_polling"
    }.to change { AppSetting.current.tap(&:reload).polling_paused }.from(true).to(false)
      .and change { AdminAction.where(action: "unpause_polling").count }.by(1)

    expect {
      post "/api/v1/app/admin/console/pause_runs"
    }.to change { AppSetting.current.tap(&:reload).runs_paused }.from(false).to(true)
      .and change { AdminAction.where(action: "pause_runs").count }.by(1)
    expect(parse_body.dig("settings", "runs_paused")).to be true

    expect {
      post "/api/v1/app/admin/console/unpause_runs"
    }.to change { AppSetting.current.tap(&:reload).runs_paused }.from(true).to(false)
      .and change { AdminAction.where(action: "unpause_runs").count }.by(1)
  end

  it "does not expose Epic merge-train mutation routes" do
    sign_in_as(admin)

    post "/api/v1/app/admin/console/enable_merge_train"
    expect(response).to have_http_status(:not_found)

    post "/api/v1/app/admin/console/disable_merge_train"
    expect(response).to have_http_status(:not_found)
  end

  it "clears GitHub cache entries" do
    sign_in_as(admin)
    target = Factories.user(email_address: "target@example.com")
    cache = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(cache)
    # The production cache uses glob patterns and reports the number removed.
    entries = [ "github_etag/u#{target.id}/a", "github_etag/u#{target.id}/b", "github_etag/u#{admin.id}/a" ]
    entries.each { |key| cache.write(key, "etag") }
    allow(cache).to receive(:delete_matched).and_wrap_original do |original, pattern, *args|
      next original.call(pattern, *args) unless pattern.is_a?(String)

      entries.count { |key| File.fnmatch?(pattern, key) && cache.delete(key) }
    end

    post "/api/v1/app/admin/console/clear_github_cache", params: { user_id: target.id }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("ok" => true, "message" => a_string_including(target.email_address, "2"))
    expect(entries.select { |key| cache.exist?(key) }).to eq([ "github_etag/u#{admin.id}/a" ])
    expect(AdminAction.where(action: "clear_github_cache").sole.params).to include("cleared_count" => 2)
  end

  it "reports and logs GitHub cache clear failures" do
    sign_in_as(admin)
    error = RuntimeError.new("cache backend unavailable")
    allow(Rails.cache).to receive(:delete_matched).and_call_original
    allow(Rails.cache).to receive(:delete_matched).with("github_etag/*").and_raise(error)
    allow(Rails.logger).to receive(:warn).and_call_original

    post "/api/v1/app/admin/console/clear_github_cache"

    expect(response).to have_http_status(:ok)
    expect(parse_body["ok"]).to be false
    expect(parse_body["message"]).to be_present
    expect(Rails.logger).to have_received(:warn).with(a_string_including(error.class.name, error.message)).at_least(:once)
    action = AdminAction.find_by!(action: "clear_github_cache")
    expect(action.params).to include(
      "source" => "app",
      "scope" => "github_etag/*",
      "ok" => false,
      "error_class" => "RuntimeError",
      "error_message" => "cache backend unavailable"
    )
  end
end
