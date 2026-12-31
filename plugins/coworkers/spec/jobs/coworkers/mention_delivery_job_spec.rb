require "rails_helper"

RSpec.describe Coworkers::MentionDeliveryJob do
  include ActiveJob::TestHelper

  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:source_chat) { ChatSession.create!(user: owner, repository: repository, title: "Source") }
  let(:scope) { Syrus::EffectScope.new(label: "mention delivery job spec") }

  def coworker(name, handle)
    Coworkers::Coworker.create!(owner_user: owner, name:, handle:, workspace_repo: repository.remote_url)
  end

  before do
    Coworkers::ChatExtension.install_into(scope)
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
  end

  after { scope.dispose }

  it "keeps mention delivery on the chat queue within the coworkers concurrency boundary" do
    expect(described_class).to be < PluginJob
    expect(described_class.plugin_slug).to eq("coworkers")
    expect(described_class.new.queue_name).to eq("chat")
    expect(described_class.concurrency_group.call).to eq("plugin_coworkers")
  end

  it "queues only the first rostered mention and starts its hidden session turn" do
    first = coworker("Maya", "maya-delivery")
    second = coworker("Rin", "rin-delivery")
    [ first, second ].each { |agent| Coworkers::ChatAgent.create!(chat_session: source_chat, coworker: agent, added_by_user: owner) }
    text = "@maya-delivery and @rin-delivery please help"
    mentions = source_chat.resolve_mentions(text)

    expect(source_chat.should_trigger_agent?(mentions)).to be(false)
    message = source_chat.messages.create!(
      role: "user", content: { "text" => text }, mentions:, sender_user: owner, skip_turn_trigger: true
    )

    deliveries = enqueued_jobs.select { |job| job.fetch(:job) == described_class }
    expect(deliveries.one?).to be(true)
    expect(deliveries.sole.fetch(:args)).to eq([ message.id, first.id ])

    clear_enqueued_jobs
    described_class.perform_now(message.id, first.id)
    link = Coworkers::Chat.find_by!(coworker: first, source_chat_session: source_chat, role: "mention")
    expect(enqueued_jobs).to include(hash_including(job: ChatTurnJob, args: [ link.chat_session_id, link.chat_session.messages.last.id ]))
    expect(Coworkers::Chat.where(coworker: second, role: "mention")).to be_empty
  end

  it "does not deliver a claimed mention after its receiver is archived" do
    receiver = coworker("Maya", "maya-archived-delivery")
    Coworkers::ChatAgent.create!(chat_session: source_chat, coworker: receiver, added_by_user: owner)
    text = "@maya-archived-delivery please help"
    message = source_chat.messages.create!(
      role: "user", content: { "text" => text }, mentions: source_chat.resolve_mentions(text),
      sender_user: owner, skip_turn_trigger: true
    )
    receiver.update!(state: "archived")
    clear_enqueued_jobs

    expect { described_class.perform_now(message.id, receiver.id) }
      .not_to change { Coworkers::Chat.where(role: "mention").count }
    expect(enqueued_jobs).not_to include(hash_including(job: ChatTurnJob))
  end

  it "stops a claimed mention when deletion commits before the operation lock is acquired" do
    receiver = coworker("Maya", "maya-deleted-delivery")
    Coworkers::ChatAgent.create!(chat_session: source_chat, coworker: receiver, added_by_user: owner)
    text = "@maya-deleted-delivery please help"
    message = source_chat.messages.create!(
      role: "user", content: { "text" => text }, mentions: source_chat.resolve_mentions(text),
      sender_user: owner, skip_turn_trigger: true
    )
    job = described_class.new
    allow(Coworkers::OperationLock).to receive(:with).with(receiver, wait: 30) do |_coworker, wait:, &block|
      receiver.destroy!
      block.call
    end
    expect(job).not_to receive(:deliver)
    expect(Coworkers::MentionSession).not_to receive(:fail!)

    expect { job.perform(message.id, receiver.id) }.to raise_error(ActiveRecord::RecordNotFound)

    expect(Coworkers::Chat.where(role: "mention")).to be_empty
    expect(enqueued_jobs).not_to include(hash_including(job: ChatTurnJob))
  end

  it "applies the coworker hop cap to a relayed mention" do
    sender = coworker("Maya", "maya-hop")
    receiver = coworker("Rin", "rin-hop")
    Coworkers::ChatAgent.create!(chat_session: source_chat, coworker: receiver, added_by_user: owner)
    message = source_chat.messages.create!(
      role: "assistant",
      content: {
        "text" => "@rin-hop continue", "source" => "coworker_message",
        "coworker_message" => { "sender_id" => sender.id, "hop_count" => Coworkers::MessageDispatcher::MAX_HOPS }
      },
      skip_turn_trigger: true
    )

    expect { described_class.perform_now(message.id, receiver.id) }
      .not_to change { Coworkers::Chat.where(role: "mention").count }
    expect(source_chat.messages.last.extract_text_from_content).to include("hop limit")
  end

  it "refuses a rate-limited relayed mention without creating a session or turn" do
    sender = coworker("Maya", "maya-rate-limited")
    receiver = coworker("Rin", "rin-rate-limited")
    Coworkers::ChatAgent.create!(chat_session: source_chat, coworker: receiver, added_by_user: owner)
    message = source_chat.messages.create!(
      role: "assistant",
      content: {
        "text" => "@rin-rate-limited continue", "source" => "coworker_message",
        "coworker_message" => { "sender_id" => sender.id, "hop_count" => 1 }
      },
      skip_turn_trigger: true
    )
    travel_to(Time.utc(2026, 11, 1, 10, 9, 23))
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    Coworkers::MessageRateLimiter::LIMIT.times do
      expect(Coworkers::MessageRateLimiter.reserve(sender:, receiver:)).to be_allowed
    end
    clear_enqueued_jobs

    expect { described_class.perform_now(message.id, receiver.id) }
      .not_to change { Coworkers::Chat.where(role: "mention").count }

    expect(enqueued_jobs).not_to include(hash_including(job: ChatTurnJob))
    refusals = source_chat.messages.where(role: "system")
    expect(refusals.one?).to be(true)
    expect(refusals.sole.extract_text_from_content).to include("rate limit reached", "37 seconds")
  end
end
