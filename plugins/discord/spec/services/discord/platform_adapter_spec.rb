require "rails_helper"

RSpec.describe Discord::PlatformAdapter do
  let(:identity) { double(external_id: "42") }
  let(:sent) { [] }

  before do
    allow(Discord::BotAccess).to receive(:send_dm) do |user_id:, text:|
      # Discord rejects an empty message, which ends the whole delivery.
      raise ArgumentError, "Cannot send an empty message" if text.empty?

      sent << text
    end
  end

  def deliver(text)
    described_class.new.deliver(message: double(content: text), platform_identity: identity)
  end

  it "sends a short reply as one message" do
    deliver("hello")

    expect(sent).to eq([ "hello" ])
  end

  it "splits a long reply at the last newline within the limit" do
    deliver("#{'a' * 1500}\n#{'b' * 1000}")

    expect(sent).to eq([ "a" * 1500, "b" * 1000 ])
  end

  # Regression: a reply over the limit whose only newline in the first chunk
  # is its first character was split at 0, so the first chunk was empty;
  # Discord rejects it and the rescue dropped the whole reply.
  it "delivers a long reply that starts with a newline" do
    deliver("\n#{'a' * 2500}")

    expect(sent.join.delete("\n")).to eq("a" * 2500)
    expect(sent).to all(satisfy { |chunk| chunk.length.between?(1, described_class::DISCORD_MAX_CHARS) })
  end
end
