require "rails_helper"
require_relative "../support/discord_bot_account"

# Conformance (formal/ORACLE.md): plugins/discord/formal/fixtures/
# discord_split.json is what the Split model's fixed splitter posts for each
# text (nothing for a blank text, else splitTop with the newline-at-0 guard),
# at the code's limit of 2000 characters: boundary texts plus a sample drawn
# by `discord_oracle fixture discord_split` (a `sampled` model; draw a wider
# one with `discord_oracle sample discord_split <seed> <count>`).
#
# Each text is delivered through the real Discord::PlatformAdapter#deliver,
# the brokered bot account and Discord::Client. Only Discord's HTTP API is
# stubbed (WebMock): the stub stands in for Discord accepting every message,
# and records each posted message in order.
RSpec.describe "Discord Split model conformance" do
  fixture = FormalConformance.fixture("discord_split")
  cases = fixture.cases
  api = "https://discord.com/api/v10"
  characters = { "a" => "a", "sp" => " ", "nl" => "\n" }.freeze

  text_of = ->(runs) { runs.map { |name, count| characters.fetch(name) * count }.join }

  let(:identity) { Factories.platform_identity(platform: "discord", external_id: "42") }
  let(:session) { ChatSession.create!(user: identity.user) }
  let(:posted) { [] }

  before do
    stub_request(:get, "#{api}/users/@me").to_return(status: 200, body: JSON.generate("username" => "SyrusBot"))
    connect_discord_bot!(stub_http: false)
    stub_request(:post, "#{api}/users/@me/channels").with(body: { recipient_id: "42" })
      .to_return(status: 200, body: JSON.generate("id" => "dm-42"))
    stub_request(:post, "#{api}/channels/dm-42/messages").to_return do |request|
      posted << JSON.parse(request.body).fetch("content")
      { status: 200, body: JSON.generate("id" => "m#{posted.size}") }
    end
  end

  it "samples texts on both sides of the limit, blank texts, and multi-chunk replies" do
    expect(fixture.mode).to eq("sampled")
    limit = Discord::PlatformAdapter::DISCORD_MAX_CHARS
    expect(cases).to all(include("max" => limit))
    texts = cases.map { |c| text_of.call(c.fetch("text")) }
    expect(texts).to include("", "a" * limit, "a" * (limit + 1))
    expect(texts).to include(satisfy { |text| text.start_with?("\n") && text.length > limit })
    sent_counts = cases.map { |c| c.fetch("sent").size }
    expect(sent_counts.count(0)).to be > 2
    expect(sent_counts.count(1)).to be > 20
    expect(sent_counts.count { |n| n >= 3 }).to be > 10
  end

  cases.each_with_index do |example, index|
    text = text_of.(example.fetch("text"))
    sent = example.fetch("sent").map(&text_of)

    it "posts #{sent.size} message(s) of #{sent.map(&:length)} characters for case #{index} (#{text.length} characters)" do
      message = ChatMessage.new(chat_session: session, role: "assistant", content: { "text" => text })

      Discord::PlatformAdapter.new.deliver(message:, platform_identity: identity)

      expect(posted).to eq(sent)
      expect(posted).to all(satisfy { |chunk| !chunk.strip.empty? })
      expect(posted.join.delete(" \n")).to eq(text.delete(" \n"))
    end
  end

  # Regression: a reply opening with whitespace and a newline was cut at that
  # newline, so the first posted message was blank and Discord rejected it.
  it "never posts a blank chunk when a long reply opens with whitespace" do
    text = " \n" + ("a" * 2500)
    message = ChatMessage.new(chat_session: session, role: "assistant", content: { "text" => text })

    Discord::PlatformAdapter.new.deliver(message:, platform_identity: identity)

    expect(posted).not_to be_empty
    expect(posted).to all(satisfy { |chunk| !chunk.strip.empty? })
    expect(posted.join.delete(" \n")).to eq("a" * 2500)
  end
end
