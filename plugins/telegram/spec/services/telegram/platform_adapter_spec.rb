require "rails_helper"
require_relative "../../support/telegram_bot_account"

RSpec.describe Telegram::PlatformAdapter do
  let(:chunks_sent) { [] }

  before do
    connect_telegram_bot!
    stub_request(:post, "https://api.telegram.org/bottelegram-bot-token/sendMessage").with(body: hash_including(chat_id: "42"))
      .to_return do |request|
        chunks_sent << JSON.parse(request.body).fetch("text")
        { body: { ok: true }.to_json }
      end
  end

  let(:identity) { Factories.platform_identity(platform: "telegram", external_id: "42") }
  let(:session) { ChatSession.create!(user: identity.user) }

  describe "#deliver" do
    context "with a text message" do
      let(:message) { ChatMessage.new(chat_session: session, role: "assistant", content: { "text" => "Hello from Syrus" }) }

      it "sends the message text to the identity's external_id" do
        described_class.new.deliver(message: message, platform_identity: identity)

        expect(chunks_sent).to eq([ "Hello from Syrus" ])
      end
    end

    context "with canonical assistant content blocks" do
      let(:message) do
        ChatMessage.new(
          chat_session: session,
          role: "assistant",
          content: [
            { "type" => "text", "text" => "Hello" },
            { "type" => "thinking", "text" => "internal note" },
            { "type" => "text", "text" => "\nfrom Syrus" }
          ]
        )
      end

      it "delivers joined text blocks" do
        described_class.new.deliver(message: message, platform_identity: identity)

        expect(chunks_sent).to eq([ "Hello\nfrom Syrus" ])
      end
    end

    context "with a string content" do
      let(:message) { ChatMessage.new(chat_session: session, role: "assistant", content: "plain text content") }

      it "delivers the string directly" do
        described_class.new.deliver(message: message, platform_identity: identity)

        expect(chunks_sent).to eq([ "plain text content" ])
      end
    end

    context "with canonical assistant content blocks" do
      let(:message) do
        ChatMessage.new(
          chat_session: session,
          role: "assistant",
          content: [
            { "type" => "thinking", "thinking" => "private reasoning" },
            { "type" => "text", "text" => "Visible reply" },
            { "type" => "text", "text" => "\nSecond paragraph" }
          ]
        )
      end

      it "delivers joined text blocks and skips thinking blocks" do
        described_class.new.deliver(message: message, platform_identity: identity)

        expect(chunks_sent).to eq([ "Visible reply\nSecond paragraph" ])
      end
    end

    context "with blank content" do
      let(:message) { ChatMessage.new(chat_session: session, role: "assistant", content: { "text" => "" }) }

      it "does not call send_message" do
        described_class.new.deliver(message: message, platform_identity: identity)

        expect(chunks_sent).to be_empty
      end
    end

    context "with a long message exceeding 4096 characters" do
      let(:long_text) { ("A" * 100 + "\n") * 50 }
      let(:message) { ChatMessage.new(chat_session: session, role: "assistant", content: { "text" => long_text }) }

      it "splits the message into chunks and sends each" do
        described_class.new.deliver(message: message, platform_identity: identity)

        expect(chunks_sent.length).to be >= 2
        expect(chunks_sent.join.delete("\n")).to eq(long_text.delete("\n"))
      end

      it "ensures no chunk exceeds 4096 characters" do
        described_class.new.deliver(message: message, platform_identity: identity)

        expect(chunks_sent).not_to be_empty
        expect(chunks_sent).to all(satisfy { |c| c.length <= 4096 })
      end
    end

    context "when the only newline in a 4096-char window is at index 0" do
      let(:long_text) { "\n" + ("A" * 5000) }
      let(:message) { ChatMessage.new(chat_session: session, role: "assistant", content: { "text" => long_text }) }

      it "does not send an empty chunk" do
        described_class.new.deliver(message: message, platform_identity: identity)

        expect(chunks_sent).not_to include("")
        expect(chunks_sent.join).to eq(long_text)
      end
    end

    context "when Telegram::Client raises an error" do
      let(:message) { ChatMessage.new(chat_session: session, role: "assistant", content: { "text" => "Hello" }) }

      it "logs the error and does not re-raise" do
        allow(Telegram::Client).to receive(:new).and_raise(RuntimeError, "network failure")

        allow(Rails.logger).to receive(:error).and_call_original
        expect { described_class.new.deliver(message: message, platform_identity: identity) }.not_to raise_error
        expect(Rails.logger).to have_received(:error).with(include("Telegram::PlatformAdapter"))
      end
    end
  end

  describe PlatformDelivery::Registry do
    it "returns a Telegram::PlatformAdapter for the telegram platform" do
      expect(described_class.for("telegram")).to be_a(Telegram::PlatformAdapter)
    end
  end
end
