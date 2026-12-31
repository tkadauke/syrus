require "rails_helper"

# Regression: Rails.cache writes clear Active Record's query cache, so every
# caller of AppSetting.current in one read request re-read the singleton row --
# 27 times for one dashboard chrome request in production.
RSpec.describe "AppSetting reads per request", :ci_only, type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }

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

  # Confirming a chat proposal is a write, but it starts the Job inside the
  # request, through dispatch code that background jobs run with the row
  # cached; uncached, it re-read the row after each write in the confirm.
  it "reads the app settings row at most once while confirming a chat proposal" do
    chat = ChatSession.create!(user: user, repository: repo, last_message_at: Time.current)
    proposal = chat.proposals.create!(slug: "build-aqueduct", title: "Build aqueduct", body: "Carry water.", kind: "job")

    reads = app_setting_reads { post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm" }

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.job.workflows).to be_present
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
