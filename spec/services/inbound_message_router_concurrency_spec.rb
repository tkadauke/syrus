require "rails_helper"

RSpec.describe "Inbound message router concurrency" do
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  before do
    clear_enqueued_jobs
    @user = Factories.user
    @identity = Factories.platform_identity(user: @user, platform: "slack", external_id: "concurrent-sender")
  end

  after do
    ChatIngressReceipt.where(sender_user: @user).destroy_all
    ChatSession.where(user: @user).destroy_all
    @identity.destroy!
    complete_memory_offboarding!(@user)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "creates and triggers exactly one message for concurrent duplicate delivery" do
    ready = Queue.new
    start = Queue.new
    threads = Array.new(2) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          InboundMessageRouter.new(
            platform: "slack",
            external_id: @identity.external_id,
            external_handle: "alice",
            message_text: "Only once",
            native_message_id: "update-9",
            conversation_id: "dm-concurrent"
          ).call
        end
      end
    end
    threads.each_index { |index| raise "delivery #{index} never became ready" unless ready.pop(timeout: 60) }
    threads.size.times { start << true }
    results = threads.map.with_index do |thread, index|
      thread.join(60) || raise("delivery #{index} never completed")
      thread.value
    end

    session = ChatSession.where(user: @user, origin_platform: "slack").sole
    expect(results.map(&:session)).to all(eq(session))
    expect(ChatMessage.where(sender_user: @user, content: { "text" => "Only once" }).count).to eq(1)
    expect(enqueued_jobs.count { |job| job.fetch(:job) == ChatTurnJob }).to eq(1)
  ensure
    threads&.each { start << true }
    threads&.each { |thread| thread.join(60) }
  end
end
