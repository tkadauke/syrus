require "rails_helper"

# Regression: Rails.cache writes clear Active Record's query cache, so every
# caller of AppSetting.current in one read request re-read the singleton row --
# 27 times for one dashboard chrome request in production.
RSpec.describe "AppSetting reads per request", :ci_only, type: :request do
  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  before do
    sign_in_as(user)
    Factories.job_record(repository: repo, issue_number: 1, issue_title: "Build aqueduct", state: "queued", owner_user: user)
    AppSetting.current
  end

  def app_setting_reads
    reads = []
    counter = ->(*, payload) { reads << payload[:sql] if payload[:sql].to_s.match?(/FROM [`"]app_settings[`"]/) && !payload[:cached] }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
    reads
  end

  it "reads the app settings row at most once in a dashboard chrome request" do
    reads = app_setting_reads { get "/api/v1/app/dashboard", params: { subject: "job", section: "chrome" } }

    expect(response).to have_http_status(:ok)
    expect(reads.size).to be <= 1, "app_settings read #{reads.size} times:\n#{reads.uniq.join("\n")}"
  end

  it "sees changes to app settings after the request ends" do
    get "/api/v1/app/dashboard", params: { subject: "job", section: "chrome" }

    expect(response).to have_http_status(:ok)
    # Simulate writes by a different process, bypassing the request object.
    settings = AppSetting.find(AppSetting.current.id)
    [ !settings.polling_paused?, settings.polling_paused? ].each do |paused|
      settings.update!(polling_paused: paused)
      expect(AppSetting.polling_paused?).to eq(paused)
    end
  end
end
