require "rails_helper"
require_relative "../support/discord_bot_account"

RSpec.describe "Discord linking model conformance" do
  fixture = FormalConformance.fixture("discord_linking")

  it "passes Discord's fixed platform and author fields to the real consumer" do
    example = fixture.cases.fetch(0)
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    user = Factories.user
    token = PlatformIdentityLinking.generate(user:, platform: example.fetch("platform"))
    sender = { "id" => 42, "username" => "alice" }
    connect_discord_bot!
    event = { "t" => "MESSAGE_CREATE", "d" => { "author" => sender, "content" => "/link #{token}" } }
    stub_request(:post, "https://discord.com/api/v10/users/@me/channels").to_return(body: "{}")
    client = Discord::GatewayClient.new(token: "test")
    allow(client).to receive(:run).and_yield(event)
    allow(Discord::Provider).to receive(:gateway_client_factory).and_return(->(**) { client })

    Discord::GatewayConnectionJob.perform_now

    identity = PlatformIdentity.find_by!(platform: example.fetch("platform"), external_id: "42")
    expect(identity).to have_attributes(user:, external_handle: "alice")
  end
end
