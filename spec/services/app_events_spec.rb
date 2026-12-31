require "rails_helper"

RSpec.describe AppEvents, :app_events do
  it "broadcasts a stable JSON event envelope to the user's app channel" do
    user = Factories.user
    occurred_at = Time.zone.local(2026, 5, 30, 12, 0, 1, 123_000)

    allow(AppUserChannel).to receive(:broadcast_to)

    described_class.broadcast(
      user: user,
      type: "job.updated",
      resource: "job",
      id: 42,
      changed: %i[state pr_number],
      payload: { "state" => "running" },
      revision: 7,
      occurred_at: occurred_at
    )

    expect(AppUserChannel).to have_received(:broadcast_to).with(
      user,
      {
        "v" => ApiVersion::CURRENT,
        "type" => "job.updated",
        "resource" => "job",
        "id" => 42,
        "sequence" => 1,
        "changed" => %w[state pr_number],
        "occurred_at" => "2026-05-30T12:00:01.123Z",
        "revision" => 7,
        "payload" => { "state" => "running" }
      }
    )
  end

  # Production: a grader Run failed because its after-commit progress
  # broadcast timed out waiting for the user's sequence row.
  it "delivers the event unsequenced instead of raising when the sequence row is locked" do
    user = Factories.user
    allow(AppUserChannel).to receive(:broadcast_to)
    allow(User).to receive(:where).and_call_original
    allow(User).to receive(:where).with(id: user.id).and_raise(
      ActiveRecord::LockWaitTimeout, "Lock wait timeout exceeded; try restarting transaction"
    )

    expect {
      described_class.broadcast(user: user, type: "job.progress", resource: "job", id: 7)
    }.not_to raise_error

    expect(AppUserChannel).to have_received(:broadcast_to) do |target, event|
      expect(target).to eq(user)
      expect(event).to include("type" => "job.progress", "id" => 7)
      expect(event).not_to have_key("sequence")
    end
  end

  it "omits revision when the caller doesn't pass one" do
    user = Factories.user
    allow(AppUserChannel).to receive(:broadcast_to)

    described_class.broadcast(user: user, type: "epic.updated", resource: "epic", id: 1)

    expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_excluding("revision"))
  end

  it "stamps a per-user monotonically increasing sequence across broadcasts" do
    user = Factories.user
    other_user = Factories.user
    broadcasts = []
    allow(AppUserChannel).to receive(:broadcast_to) { |target, event| broadcasts << [ target, event ] }

    3.times { described_class.broadcast(user: user, type: "job.updated", resource: "job", id: 1) }
    described_class.broadcast(user: other_user, type: "job.updated", resource: "job", id: 1)

    user_sequences = broadcasts.select { |target, _event| target == user }.map { |_target, event| event["sequence"] }
    other_user_sequences = broadcasts.select { |target, _event| target == other_user }.map { |_target, event| event["sequence"] }

    expect(user_sequences).to eq([ 1, 2, 3 ])
    expect(other_user_sequences).to eq([ 1 ])
  end

  # Regression: the per-user sequence is a counter on the user's row. A
  # broadcast inside a caller's transaction held that row lock until the outer
  # transaction committed, so one slow transaction made every other broadcast
  # for the same user time out and fail unrelated Runs.
  describe "inside a transaction" do
    let(:user) { Factories.user }

    before { allow(AppUserChannel).to receive(:broadcast_to) }

    it "neither touches the user's sequence nor delivers until the transaction commits" do
      user.update_columns(app_event_sequence: 4)

      expect {
        ActiveRecord::Base.transaction do
          described_class.broadcast(user: user, type: "updated", resource: "job", id: 1)

          expect(user.reload.app_event_sequence).to eq(4)
          expect(AppUserChannel).not_to have_received(:broadcast_to)
        end
      }.not_to raise_error

      expect(user.reload.app_event_sequence).to eq(5)
      expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including("sequence" => 5)).once
    end

    it "delivers nothing for a change that rolls back" do
      ActiveRecord::Base.transaction do
        described_class.broadcast(user: user, type: "updated", resource: "job", id: 1)
        raise ActiveRecord::Rollback
      end

      expect(AppUserChannel).not_to have_received(:broadcast_to)
    end
  end

  describe ".broadcast_job_resource" do
    it "broadcasts a sequence-less event envelope to the job-scoped stream, never to the user channel" do
      occurred_at = Time.zone.local(2026, 5, 30, 12, 0, 1, 123_000)
      allow(ActionCable.server).to receive(:broadcast)
      allow(AppUserChannel).to receive(:broadcast_to)

      described_class.broadcast_job_resource(
        job_id: 9,
        type: "workflow.updated",
        resource: "workflow",
        id: 5,
        changed: %i[state],
        payload: { fields: { state: "running" } },
        revision: 3,
        occurred_at: occurred_at
      )

      expect(ActionCable.server).to have_received(:broadcast).with(
        "job_resource:9",
        {
          "v" => ApiVersion::CURRENT,
          "type" => "workflow.updated",
          "resource" => "workflow",
          "id" => 5,
          "job_id" => 9,
          "changed" => %w[state],
          "occurred_at" => "2026-05-30T12:00:01.123Z",
          "revision" => 3,
          "payload" => { "fields" => { "state" => "running" } }
        }
      )
      expect(AppUserChannel).not_to have_received(:broadcast_to)
    end

    it "matches the stream JobChannel subscribes to" do
      expect(JobChannel.stream_name(9)).to eq("job_resource:9")
    end
  end

  describe ".broadcast_chat_resource" do
    it "broadcasts a sequence-less event envelope only to current participants' streams" do
      owner = Factories.user
      removed_user = Factories.user
      chat = ChatSession.create!(user: owner, conversation_kind: "group")
      removed_participant = chat.chat_participants.create!(user: removed_user, role: "member")
      removed_participant.destroy!
      allow(ActionCable.server).to receive(:broadcast)
      allow(AppUserChannel).to receive(:broadcast_to)

      described_class.broadcast_chat_resource(
        chat_session_id: chat.id,
        type: "updated",
        resource: "chat",
        id: chat.id,
        changed: %w[messages],
        payload: { action: "replace_tail" }
      )

      expect(ActionCable.server).to have_received(:broadcast).with(
        ChatChannel.stream_name(chat.id, owner.id),
        hash_including(
          "type" => "updated",
          "resource" => "chat",
          "id" => chat.id,
          "changed" => %w[messages],
          "payload" => { "action" => "replace_tail" }
        )
      )
      expect(ActionCable.server).not_to have_received(:broadcast).with(
        ChatChannel.stream_name(chat.id, removed_user.id),
        anything
      )
      expect(AppUserChannel).not_to have_received(:broadcast_to)
    end

    # A user a chat is shared with may open it and subscribe to its ChatChannel
    # (accessible_chat_sessions includes shares), but resource events went only
    # to participants, so a share viewer's open chat never received new
    # messages; while connected, Chat.tsx does not poll, so it stayed stale.
    it "also reaches users the chat is shared with, and no one else" do
      owner = Factories.user
      viewer = Factories.user
      outsider = Factories.user
      chat = ChatSession.create!(user: owner, title: "Shared")
      ChatShare.create!(chat_session: chat, target: viewer, shared_by_user: owner)
      allow(ActionCable.server).to receive(:broadcast)

      described_class.broadcast_chat_resource(chat_session_id: chat.id, type: "updated", resource: "chat", id: chat.id)

      expect(ActionCable.server).to have_received(:broadcast).with(ChatChannel.stream_name(chat.id, owner.id), anything)
      expect(ActionCable.server).to have_received(:broadcast).with(ChatChannel.stream_name(chat.id, viewer.id), anything)
      expect(ActionCable.server).not_to have_received(:broadcast).with(ChatChannel.stream_name(chat.id, outsider.id), anything)
    end

    it "matches the stream ChatChannel subscribes to" do
      expect(ChatChannel.stream_name(4, 9)).to eq("chat_resource:4:user:9")
    end
  end

  # The spec harness silences app events for every example that does not ask
  # for them (spec/support/app_events.rb). These examples ask, and silence
  # their own thread explicitly.
  describe "while its thread is silenced" do
    let(:user) { Factories.user }

    def channel_broadcasts
      streams = []
      subscriber = ->(*, payload) { streams << payload[:broadcasting] }
      ActiveSupport::Notifications.subscribed(subscriber, "broadcast.action_cable") { yield }
      streams
    end

    it "sends nothing on any channel and takes no sequence number" do
      chat = ChatSession.create!(user: user)
      described_class.silenced = true

      streams = channel_broadcasts do
        described_class.broadcast(user: user, type: "job.updated", resource: "job", id: 1)
        described_class.broadcast_job_resource(job_id: 1, type: "run.updated", resource: "run", id: 2)
        described_class.broadcast_chat_resource(chat_session_id: chat.id, type: "updated", resource: "chat", id: chat.id)
      end

      expect(streams).to be_empty
      expect(user.reload.app_event_sequence).to eq(0)
    end

    it "leaves another thread's events alone" do
      described_class.silenced = true

      streams = channel_broadcasts do
        Thread.new { described_class.broadcast(user: user, type: "job.updated", resource: "job", id: 1) }.join
      end

      expect(streams).to eq([ AppUserChannel.broadcasting_for(user) ])
    end
  end

  describe "delivery metrics" do
    around do |example|
      original_registry = Syrus::Metrics.registry
      Syrus::Metrics.reset!
      described_class.declare_metrics!
      example.run
    ensure
      Syrus::Metrics.instance_variable_set(:@registry, original_registry)
    end

    def delivered_by_resource
      Syrus::Metrics.counter(:syrus_app_events_delivered_total).samples
        .to_h { |labels, value| [ labels[:resource], value ] }
    end

    it "counts every broadcast path (user channel, job resource, chat resource) by resource" do
      allow(AppUserChannel).to receive(:broadcast_to)
      allow(ActionCable.server).to receive(:broadcast)

      described_class.broadcast(user: Factories.user, type: "job.updated", resource: "job", id: 1)
      described_class.broadcast_job_resource(job_id: 1, type: "workflow.updated", resource: "workflow", id: 2)
      described_class.broadcast_chat_resource(chat_session_id: 1, type: "updated", resource: "chat", id: 1)
      described_class.broadcast_job_resource(job_id: 1, type: "workflow.updated", resource: "workflow", id: 3)

      expect(delivered_by_resource).to eq("job" => 1, "workflow" => 2, "chat" => 1)
    end
  end
end
