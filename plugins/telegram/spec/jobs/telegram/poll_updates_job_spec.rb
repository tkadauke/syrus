require "rails_helper"
require_relative "../../support/telegram_bot_account"

RSpec.describe Telegram::PollUpdatesJob do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:token) { "bot-token-xyz" }

  around do |example|
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    enable_telegram_plugin!
    example.run
  ensure
    Rails.cache = original_cache
  end

  let(:api) { "https://api.telegram.org/bot#{token}" }

  def deliver_updates(updates)
    stub_request(:get, "#{api}/getUpdates").with(query: hash_including("offset" => "0"))
      .to_return(body: { ok: true, result: updates }.to_json)
  end

  before do
    connect_telegram_bot!(token: token)
    AppSetting.current.update!(telegram_update_offset: 0)
    deliver_updates([])
    stub_request(:post, "#{api}/sendMessage").to_return(body: { ok: true }.to_json)
    allow_any_instance_of(described_class).to receive(:duplicate_running?).and_return(false)
  end

  after { clear_enqueued_jobs }

  describe "connector status" do
    it "is reported with the telegram platform by PlatformDelivery::Registry" do
      statuses = PlatformDelivery::Registry.start_connectors_with_status!

      expect(statuses).to include(hash_including(name: "Telegram::PollUpdatesJob", platform: "telegram"))
    end
  end

  describe "bot access" do
    it "returns true when the bot account is connected" do
      expect(Telegram::BotAccess.configured?).to be true
    end

    it "returns false when the bot account is disconnected" do
      ConnectedAccounts::Account.update_all(status: "revoked")
      expect(Telegram::BotAccess.configured?).to be false
    end
  end

  describe "re-enqueue behaviour" do
    it "re-enqueues itself after perform when configured" do
      expect { described_class.new.perform }.to have_enqueued_job(described_class)
    end

    it "does not re-enqueue when token is absent" do
      ConnectedAccounts::Account.update_all(status: "revoked")
      expect { described_class.new.perform }.not_to have_enqueued_job(described_class)
    end

    it "re-enqueues with backoff when fetching updates fails" do
      stub_request(:get, "#{api}/getUpdates").with(query: hash_including("offset" => "0")).to_timeout
      allow(Rails.logger).to receive(:error)

      expect { described_class.new.perform }
        .to have_enqueued_job(described_class).at(
          a_value_within(1.second).of(PlatformPollingJob::ERROR_RETRY_DELAY.from_now)
        )
    end
  end

  describe "#poll_once" do
    it "logs a failed update, advances its offset, and processes later updates" do
      failed_update = {
        "update_id" => 30,
        "message" => { "from" => { "id" => 99 }, "text" => "poison" }
      }
      later_update = {
        "update_id" => 31,
        "message" => { "from" => { "id" => 99 }, "text" => "next" }
      }
      deliver_updates([failed_update, later_update])

      Factories.platform_identity(user:, platform: "telegram", external_id: "99")
      allow(InboundMessageRouter).to receive(:new).and_call_original
      allow(InboundMessageRouter).to receive(:new).with(hash_including(message_text: "poison")).and_raise(ActiveRecord::RecordInvalid)
      allow(Rails.logger).to receive(:error).and_call_original

      described_class.new.perform

      expect(Rails.logger).to have_received(:error).with(include("Telegram update 30"))
      expect(ChatIngressReceipt.find_by!(sender_user: user).chat_message.content).to eq("text" => "next")
      expect(AppSetting.current.reload.telegram_update_offset).to eq(32)
    end

    context "with a text message from a linked user" do
      let(:identity) { Factories.platform_identity(user: user, platform: "telegram", external_id: "99") }

      before { identity }

      it "routes the message via InboundMessageRouter" do
        update = {
          "update_id" => 1,
          "message" => {
            "from" => { "id" => 99, "username" => "alice" },
            "text" => "Hello Syrus"
          }
        }
        deliver_updates([update])

        allow(InboundMessageRouter).to receive(:new).and_call_original

        described_class.new.perform

        expect(InboundMessageRouter).to have_received(:new).with(hash_including(
          platform: "telegram",
          external_id: "99",
          external_handle: "alice",
          message_text: "Hello Syrus",
          native_message_id: "1",
          conversation_id: "99"
        ))
        receipt = ChatIngressReceipt.find_by!(sender_user: user)
        expect(receipt.chat_message.content).to eq("text" => "Hello Syrus")
        expect(receipt.chat_session.origin_platform).to eq("telegram")
      end

      it "advances telegram_update_offset after processing" do
        update = {
          "update_id" => 42,
          "message" => {
            "from" => { "id" => 99, "username" => "alice" },
            "text" => "ping"
          }
        }
        deliver_updates([update])

        described_class.new.perform

        expect(AppSetting.current.reload.telegram_update_offset).to eq(43)
      end
    end

    context "with a text message from an unlinked sender" do
      it "sends a 'not linked' reply" do
        update = {
          "update_id" => 5,
          "message" => {
            "from" => { "id" => 777, "username" => "stranger" },
            "text" => "hello"
          }
        }
        deliver_updates([update])

        described_class.new.perform

        expect(a_request(:post, "#{api}/sendMessage").with { |request|
          body = JSON.parse(request.body)
          body["chat_id"] == 777 && body.fetch("text").include?("don't recognize")
        }).to have_been_made
      end
    end

    context "with a /start linking message" do
      let(:link_token) { PlatformIdentityLinking.generate(user: user, platform: "telegram") }

      def linking_update(token: link_token, from_id: 555, username: "linker", update_id: 10)
        {
          "update_id" => update_id,
          "message" => {
            "from" => { "id" => from_id, "username" => username },
            "text" => "/start #{token}"
          }
        }
      end

      it "creates a PlatformIdentity and broadcasts the linked event" do
        update = {
          "update_id" => 10,
          "message" => {
            "from" => { "id" => 555, "username" => "linker" },
            "text" => "/start #{link_token}"
          }
        }
        deliver_updates([update])

        allow(AppEvents).to receive(:broadcast).and_call_original
        described_class.new.perform

        expect(AppEvents).to have_received(:broadcast).with(hash_including(user: user, type: "platform_identity_linked"))

        identity = PlatformIdentity.find_by!(platform: "telegram", external_id: "555")
        expect(identity.user).to eq(user)
        expect(identity.external_handle).to eq("linker")
      end

      it "sends a success reply after linking" do
        update = {
          "update_id" => 10,
          "message" => {
            "from" => { "id" => 555, "username" => "linker" },
            "text" => "/start #{link_token}"
          }
        }
        deliver_updates([update])

        described_class.new.perform

        expect(a_request(:post, "#{api}/sendMessage").with { |request|
          body = JSON.parse(request.body)
          body["chat_id"] == 555 && body.fetch("text").include?("connected")
        }).to have_been_made
      end

      it "sends an error reply when the token is expired or invalid" do
        update = {
          "update_id" => 11,
          "message" => {
            "from" => { "id" => 666, "username" => "hacker" },
            "text" => "/start bad-token"
          }
        }
        deliver_updates([update])

        described_class.new.perform

        expect(a_request(:post, "#{api}/sendMessage").with { |request|
          body = JSON.parse(request.body)
          body["chat_id"] == 666 && body.fetch("text").include?("expired, is invalid, or was already used")
        }).to have_been_made
      end

      it "refuses a token issued for Discord" do
        discord_token = PlatformIdentityLinking.generate(user: user, platform: "discord")
        update = linking_update(token: discord_token)
        deliver_updates([update])

        described_class.new.perform

        expect(PlatformIdentity.find_by(platform: "telegram", external_id: "555")).to be_nil
      end

      it "accepts a token only once" do
        updates = [ linking_update, linking_update(from_id: 556, update_id: 11) ]
        deliver_updates(updates)

        described_class.new.perform

        expect(PlatformIdentity.find_by(platform: "telegram", external_id: "555")).to be_present
        expect(PlatformIdentity.find_by(platform: "telegram", external_id: "556")).to be_nil
      end

      it "refuses to move an identity linked to another user" do
        owner = Factories.user
        Factories.platform_identity(user: owner, platform: "telegram", external_id: "555")
        update = linking_update
        deliver_updates([update])

        described_class.new.perform

        expect(PlatformIdentity.find_by!(platform: "telegram", external_id: "555").user).to eq(owner)
        expect(a_request(:post, "#{api}/sendMessage").with { |request|
          body = JSON.parse(request.body)
          body["chat_id"] == 555 && body.fetch("text").include?("Unlink it there")
        }).to have_been_made
      end
    end

    context "with non-text updates" do
      it "ignores updates without a message field" do
        update = { "update_id" => 20, "channel_post" => { "text" => "irrelevant" } }
        deliver_updates([update])

        expect(InboundMessageRouter).not_to receive(:new)

        described_class.new.perform
      end

      it "ignores messages without a text field" do
        update = {
          "update_id" => 21,
          "message" => {
            "from" => { "id" => 1, "username" => "photo_sender" },
            "photo" => [{ "file_id" => "abc" }]
          }
        }
        deliver_updates([update])

        expect(InboundMessageRouter).not_to receive(:new)

        described_class.new.perform
      end
    end
  end
end
