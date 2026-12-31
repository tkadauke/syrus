require "rails_helper"
require_relative "../support/telegram_bot_account"

RSpec.describe "Telegram linking model conformance" do
  fixture = FormalConformance.fixture("telegram_linking")

  it "passes Telegram's fixed platform and sender fields to the real consumer" do
    example = fixture.cases.fetch(0)
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    user = Factories.user
    token = PlatformIdentityLinking.generate(user:, platform: example.fetch("platform"))
    sender = { "id" => 42, "username" => "alice" }
    connect_telegram_bot!
    update = { "update_id" => 1, "message" => { "from" => sender, "text" => "/start #{token}" } }
    stub_request(:get, %r{https://api.telegram.org/bottelegram-bot-token/getUpdates})
      .to_return(body: { ok: true, result: [ update ] }.to_json)
    stub_request(:post, "https://api.telegram.org/bottelegram-bot-token/sendMessage").to_return(body: "{}")

    Telegram::PollUpdatesJob.perform_now

    identity = PlatformIdentity.find_by!(platform: example.fetch("platform"), external_id: "42")
    expect(identity).to have_attributes(user:, external_handle: "alice")
  end
end
