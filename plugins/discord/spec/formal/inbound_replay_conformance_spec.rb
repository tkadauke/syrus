require "rails_helper"
require_relative "../support/discord_bot_account"

# Conformance for DiscordModel/InboundReplay.lean. Two real Discord gateway
# handlers receive the same MESSAGE_CREATE on separate database connections,
# as Gateway RESUME or reconnect may replay it. Both are held immediately
# after the shared InboundMessageRouter has claimed or found the durable
# receipt, forcing the dangerous overlap represented by the model's claim and
# create events. The unique receipt and its row lock must leave one user
# message and one queued turn.
RSpec.describe "Discord inbound replay model conformance", :ci_only do
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  it "starts one turn when two Gateway deliveries overlap after claiming the receipt" do
    enable_discord_plugin!
    user = Factories.user
    identity = Factories.platform_identity(user:, platform: "discord", external_id: "99")
    barrier = nil
    claims = Queue.new

    allow_any_instance_of(InboundMessageRouter).to receive(:claim_receipt!).and_wrap_original do |original, **kwargs|
      receipt = original.call(**kwargs)
      claims << receipt.id
      barrier.wait(:receipt_claimed)
      receipt
    end

    event = {
      "t" => "MESSAGE_CREATE",
      "d" => {
        "id" => "replayed-message",
        "channel_id" => "direct-channel",
        "guild_id" => nil,
        "content" => "Hello Syrus",
        "author" => { "id" => "99", "username" => "alice", "bot" => false }
      }
    }
    allow(Discord::BotAccess).to receive(:configured?).and_return(true)
    allow(Discord::BotAccess).to receive(:gateway_session) do |on_event:|
      on_event.call(event.deep_dup)
      {}
    end
    writers = 2.times.map do
      lambda do |writer_barrier|
        barrier = writer_barrier
        Discord::GatewayConnectionJob.new.perform
      end
    end
    cleanup = lambda do
      ChatIngressReceipt.where(sender_user: identity.user).delete_all
      ChatSession.where(user: identity.user).find_each(&:destroy!)
      PlatformIdentity.where(id: identity.id).delete_all
      PluginRecord.find_by!(name: "discord").update!(enabled: false)
      Syrus::PluginRegistry.clear_plugin_record_cache!
      complete_memory_offboarding!(user)
      clear_enqueued_jobs
    end

    run_concurrent_writers(writers, timeout: 60, barrier_timeout: 60, cleanup:) do
      session = ChatSession.find_by!(origin_platform: "discord", user: identity.user)
      messages = session.messages.where(role: "user")

      expect(messages.count).to eq(1)
      expect(messages.first.content).to eq("text" => "Hello Syrus")
      receipt = ChatIngressReceipt.where(sender_user: identity.user).sole
      expect(claims.size).to eq(writers.size), "each Gateway delivery must reach the receipt barrier"
      expect(writers.map { claims.pop(true) }).to all(eq(receipt.id))
      expect(enqueued_jobs.count { |job| job[:job] == ChatTurnJob }).to eq(1)
    end
  end
end
