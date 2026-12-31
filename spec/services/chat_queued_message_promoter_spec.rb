require "rails_helper"

RSpec.describe ChatQueuedMessagePromoter do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user) }

  def enqueue_message(text = "Hello")
    chat.chat_queued_messages.create!(content: { "text" => text })
  end

  describe "#deliver_one_if_idle!" do
    it "discards a queued loop iteration when the loop is no longer active" do
      chat.update!(turn_in_flight: true)
      loop_record = ChatLoopCommand.new(chat_session: chat, user: user).start(prompt: "keep going")
      queued_message = chat.chat_queued_messages.pending.find_by!("content LIKE ?", "%chat_loop_id%")
      loop_record.update!(status: "paused", pending_iteration: false)
      chat.update!(turn_in_flight: false)

      expect(described_class.deliver_one_if_idle!(chat)).to be false
      expect(ChatMessage.where(chat_session: chat)).to be_empty
      expect(ChatQueuedMessage.exists?(queued_message.id)).to be false
    end

    it "expires rather than promoting a queued immediate iteration after its safety lifetime" do
      chat.update!(turn_in_flight: true)
      loop_record = ChatLoopCommand.new(chat_session: chat, user: user).start(prompt: "keep going")
      loop_record.update!(expires_at: 1.second.ago)
      chat.update!(turn_in_flight: false)

      expect(described_class.deliver_one_if_idle!(chat)).to be false
      expect(loop_record.reload).to be_completed
      expect(loop_record.terminal_reason).to eq("safety_limit_reached")
      expect(ChatMessage.where(chat_session: chat)).to be_empty
      expect(chat.chat_queued_messages.pending).to be_empty
    end

    it "continues to the next queued message after discarding an expired loop iteration" do
      chat.update!(turn_in_flight: true)
      loop_record = ChatLoopCommand.new(chat_session: chat, user: user).start(prompt: "keep going")
      enqueue_message("operator follow-up")
      loop_record.update!(expires_at: 1.second.ago)
      chat.update!(turn_in_flight: false)

      expect(described_class.deliver_one_if_idle!(chat)).to be true

      expect(loop_record.reload).to be_completed
      expect(chat.messages.last.content["text"]).to eq("operator follow-up")
      expect(chat.chat_queued_messages.pending).to be_empty
    end

    it "promotes but does not trigger an unmentioned loop iteration in a group chat" do
      group_chat = ChatSession.create!(user: user, conversation_kind: "group", turn_in_flight: true)
      group_chat.chat_participants.create!(user: Factories.user, role: "member")
      loop_record = ChatLoopCommand.new(chat_session: group_chat, user: user).start(prompt: "check the group")
      group_chat.update!(turn_in_flight: false)

      expect {
        expect(described_class.deliver_one_if_idle!(group_chat)).to be true
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(group_chat.messages.last).to have_attributes(role: "system")
      expect(group_chat.messages.last.content).to include("chat_loop_id" => loop_record.id)
      expect(group_chat.messages.last.mentions).to be_empty
      expect(group_chat.reload).not_to be_turn_in_flight
      expect(loop_record.reload).to have_attributes(pending_iteration: false, turn_in_flight: false)
    end

    it "triggers a mentioned loop iteration in a group chat" do
      group_chat = ChatSession.create!(user: user, conversation_kind: "group", turn_in_flight: true)
      group_chat.chat_participants.create!(user: Factories.user, role: "member")
      loop_record = ChatLoopCommand.new(chat_session: group_chat, user: user).start(prompt: "@syrus check the group")
      group_chat.update!(turn_in_flight: false)

      expect {
        expect(described_class.deliver_one_if_idle!(group_chat)).to be true
      }.to have_enqueued_job(ChatTurnJob).with(group_chat.id, kind_of(Integer))

      expect(group_chat.messages.last).to have_attributes(role: "system")
      expect(group_chat.messages.last.mentions).to contain_exactly(include("kind" => "syrus", "id" => "syrus"))
      expect(group_chat.reload).to be_turn_in_flight
      expect(loop_record.reload).to have_attributes(pending_iteration: false, turn_in_flight: true)
    end

    it "returns false and does nothing when stop has been requested" do
      chat.update!(stop_requested_at: Time.current)
      enqueue_message

      result = described_class.deliver_one_if_idle!(chat)

      expect(result).to be false
      expect(ChatMessage.where(chat_session: chat).count).to eq(0)
    end

    it "returns false when a turn is already in flight" do
      user_msg = chat.messages.create!(role: "user", content: { "text" => "first" })
      enqueue_message("second")

      result = described_class.deliver_one_if_idle!(chat)

      expect(result).to be false
      expect(ChatMessage.where(chat_session: chat).count).to eq(1)
    end

    it "returns false when the agent is busy" do
      allow_any_instance_of(ChatSession).to receive(:agent_busy?).and_return(true)
      enqueue_message

      result = described_class.deliver_one_if_idle!(chat)

      expect(result).to be false
    end

    it "returns false when there are no queued messages" do
      result = described_class.deliver_one_if_idle!(chat)

      expect(result).to be false
    end

    it "preserves pending content when a plugin blocks queue promotion" do
      gate = Class.new do
        def self.allow_chat_queue_promotion?(chat_session:) = false
      end
      allow(Syrus::Plugin::ChatIntegration).to receive(:contributions)
        .with(:queue_promotion_gates).and_return([ gate ])
      queued = enqueue_message("keep this pending")

      expect(described_class.deliver_one_if_idle!(chat)).to be false

      expect(queued.reload.delivered_at).to be_nil
      expect(chat.messages).to be_empty
    end

    it "promotes the oldest queued message when the session is idle" do
      enqueue_message("pending message")

      result = described_class.deliver_one_if_idle!(chat)

      expect(result).to be true
      message = ChatMessage.where(chat_session: chat).last
      expect(message.role).to eq("user")
      expect(message.content["text"]).to eq("pending message")
    end

    it "preserves an existing generated title while promoting queued messages" do
      chat.update!(title: "Generated title", title_auto_fallback: false)
      enqueue_message("pending message")

      expect(described_class.deliver_one_if_idle!(chat)).to be true

      expect(chat.reload).to have_attributes(
        title: "Generated title",
        title_auto_fallback: false
      )
    end

    it "promotes goal continuations as system messages while still triggering a turn" do
      chat.chat_queued_messages.create!(
        content: {
          "text" => "Goal continuation started.",
          "internal_prompt" => "Continue with private goal context.",
          "source" => "goal_continuation",
          "goal_continuation" => true
        }
      )

      expect {
        result = described_class.deliver_one_if_idle!(chat)
        expect(result).to be true
      }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

      message = ChatMessage.where(chat_session: chat).last
      expect(message).to have_attributes(role: "system")
      expect(message.content).to include(
        "text" => "Goal continuation started.",
        "internal_prompt" => "Continue with private goal context.",
        "source" => "goal_continuation"
      )
      expect(chat.reload).to be_turn_in_flight
    end

    it "triggers goal continuations even in group chats without an explicit mention" do
      group_chat = ChatSession.create!(user: user, conversation_kind: "group")
      group_chat.chat_participants.create!(user: Factories.user, role: "member")
      group_chat.chat_queued_messages.create!(
        content: {
          "text" => "Goal continuation started.",
          "internal_prompt" => "Continue with private goal context.",
          "source" => "goal_continuation",
          "goal_continuation" => true
        }
      )

      expect {
        described_class.deliver_one_if_idle!(group_chat)
      }.to have_enqueued_job(ChatTurnJob)

      expect(ChatMessage.where(chat_session: group_chat).last.role).to eq("system")
    end

    it "defers coding goal continuations while checkout prep is queued" do
      repository = Factories.repository(user: user)
      chat.update!(repository: repository, mode: "coding", coding_checkout_prepare_status: "queued")
      ChatGoal.create!(
        chat_session: chat,
        user: user,
        repository: repository,
        prompt: "Keep implementing",
        mode_snapshot: { "mode" => "coding", "repository_id" => repository.id }
      )
      queued = chat.chat_queued_messages.create!(
        content: {
          "text" => "Goal continuation started.",
          "internal_prompt" => "Continue with private goal context.",
          "source" => "goal_continuation",
          "goal_continuation" => true
        }
      )
      allow(ChatWorkspace).to receive(:coding_checkout_snapshot)
        .with(instance_of(ChatSession), repository)
        .and_return(exists: true, prepare_status: "queued")

      expect {
        expect(described_class.deliver_one_if_idle!(chat)).to be false
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(queued.reload.delivered_at).to be_nil
      expect(ChatMessage.where(chat_session: chat)).to be_empty
    end

    it "promotes coding goal continuations when checkout prep has succeeded" do
      repository = Factories.repository(user: user)
      chat.update!(repository: repository, mode: "coding", coding_checkout_prepare_status: "succeeded")
      ChatGoal.create!(
        chat_session: chat,
        user: user,
        repository: repository,
        prompt: "Keep implementing",
        mode_snapshot: { "mode" => "coding", "repository_id" => repository.id }
      )
      chat.chat_queued_messages.create!(
        content: {
          "text" => "Goal continuation started.",
          "internal_prompt" => "Continue with private goal context.",
          "source" => "goal_continuation",
          "goal_continuation" => true
        }
      )
      allow(ChatWorkspace).to receive(:coding_checkout_snapshot)
        .with(instance_of(ChatSession), repository)
        .and_return(exists: true, prepare_status: "succeeded")

      expect {
        expect(described_class.deliver_one_if_idle!(chat)).to be true
      }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

      expect(ChatMessage.where(chat_session: chat).last.role).to eq("system")
      expect(chat.reload).to be_turn_in_flight
    end

    it "does not gate local goal continuations on a server-side coding checkout" do
      repository = Factories.repository(user: user)
      chat.update!(repository: repository, mode: "local")
      ChatGoal.create!(
        chat_session: chat,
        user: user,
        repository: repository,
        prompt: "Keep implementing locally",
        mode_snapshot: { "mode" => "local", "repository_id" => repository.id }
      )
      chat.chat_queued_messages.create!(
        content: {
          "text" => "Goal continuation started.",
          "internal_prompt" => "Continue with private goal context.",
          "source" => "goal_continuation",
          "goal_continuation" => true
        }
      )

      expect(ChatWorkspace).not_to receive(:coding_checkout_snapshot)
      expect {
        expect(described_class.deliver_one_if_idle!(chat)).to be true
      }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

      expect(ChatMessage.where(chat_session: chat).last.role).to eq("system")
    end

    it "preserves attachments when promoting a queued message" do
      stored = chat.chat_file_attachments.build(name: "shot.png", mime_type: "image/png", byte_size: 6, checksum: "pending")
      stored.file.attach(io: StringIO.new("abc123"), filename: "shot.png", content_type: "image/png")
      stored.save!
      attachment = { "id" => stored.id }
      chat.chat_queued_messages.create!(content: { "text" => "", "attachments" => [ attachment ] })

      result = described_class.deliver_one_if_idle!(chat)

      expect(result).to be true
      message = ChatMessage.where(chat_session: chat).last
      expect(message.content).to include("text" => "", "attachments" => [ attachment ])
    end

    it "promotes deferred system messages with their system role" do
      chat.chat_queued_messages.create!(
        content: {
          "_role" => "system",
          "text" => "Proposal rejected. \"Clean up\" was discarded.",
          "source" => "proposal_notification",
          "acknowledgment" => "Rejected proposal cleanup."
        }
      )

      expect {
        expect(described_class.deliver_one_if_idle!(chat)).to be true
      }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

      message = ChatMessage.where(chat_session: chat).last
      expect(message.role).to eq("system")
      expect(message.sender_user).to be_nil
      expect(message.content).to eq(
        "text" => "Proposal rejected. \"Clean up\" was discarded.",
        "source" => "proposal_notification",
        "acknowledgment" => "Rejected proposal cleanup."
      )
      expect(chat.reload).to be_turn_in_flight
    end

    it "promotes contiguous ready system notices as one system turn" do
      first = chat.chat_queued_messages.create!(
        content: {
          "_role" => "system",
          "text" => %(Proposal confirmed. JOB-716 "Map auth" was created.),
          "source" => "proposal_notification",
          "outcome" => "confirmed",
          "acknowledgment" => "Confirmed JOB-716."
        }
      )
      second = chat.chat_queued_messages.create!(
        content: {
          "_role" => "system",
          "text" => %(Proposal rejected. "Clean up" was discarded.),
          "source" => "proposal_notification",
          "outcome" => "rejected",
          "acknowledgment" => "Rejected proposal cleanup."
        }
      )

      expect {
        expect(described_class.deliver_one_if_idle!(chat)).to be true
      }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer)).once

      message = ChatMessage.where(chat_session: chat).last
      expect(message.role).to eq("system")
      expect(message.content["source"]).to eq("queued_internal_notice_batch")
      expect(message.content["text"]).to include("Proposal confirmed. JOB-716")
      expect(message.content["text"]).to include("Proposal rejected.")
      expect(message.content["internal_prompt"]).to include("Handle them together as one idle-boundary turn")
      expect(message.content["notices"]).to contain_exactly(
        a_hash_including(
          "queued_message_id" => first.id,
          "text" => %(Proposal confirmed. JOB-716 "Map auth" was created.),
          "source" => "proposal_notification",
          "outcome" => "confirmed",
          "acknowledgment" => "Confirmed JOB-716.",
          "content" => a_hash_including("source" => "proposal_notification")
        ),
        a_hash_including(
          "queued_message_id" => second.id,
          "text" => %(Proposal rejected. "Clean up" was discarded.),
          "source" => "proposal_notification",
          "outcome" => "rejected",
          "acknowledgment" => "Rejected proposal cleanup.",
          "content" => a_hash_including("source" => "proposal_notification")
        )
      )
      expect(first.reload.delivered_at).to be_present
      expect(second.reload.delivered_at).to be_present
      expect(chat.reload).to be_turn_in_flight
    end

    it "batches ready goal continuations with adjacent system notices" do
      goal = ChatGoal.create!(
        chat_session: chat,
        user: user,
        prompt: "Keep going",
        mode_snapshot: { "mode" => "ask" }
      )
      continuation = chat.chat_queued_messages.create!(
        content: {
          "text" => "Goal continuation started.",
          "internal_prompt" => "Continue with private goal context.",
          "source" => "goal_continuation",
          "goal_continuation" => true,
          "chat_goal_id" => goal.id
        }
      )
      notice = chat.chat_queued_messages.create!(
        content: {
          "_role" => "system",
          "text" => "Proposal rejected.",
          "source" => "proposal_notification",
          "acknowledgment" => "Rejected."
        }
      )

      expect {
        expect(described_class.deliver_one_if_idle!(chat)).to be true
      }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer)).once

      message = ChatMessage.where(chat_session: chat).last
      expect(message.role).to eq("system")
      expect(message.content["source"]).to eq("queued_internal_notice_batch")
      expect(message.content["notices"]).to contain_exactly(
        a_hash_including(
          "queued_message_id" => continuation.id,
          "source" => "goal_continuation",
          "content" => a_hash_including(
            "source" => "goal_continuation",
            "goal_continuation" => true,
            "chat_goal_id" => goal.id
          )
        ),
        a_hash_including(
          "queued_message_id" => notice.id,
          "source" => "proposal_notification",
          "content" => a_hash_including("source" => "proposal_notification")
        )
      )
      expect(continuation.reload.delivered_at).to be_present
      expect(notice.reload.delivered_at).to be_present
    end

    it "does not batch authorization continuations with adjacent system notices" do
      continuation = chat.chat_queued_messages.create!(
        content: {
          "text" => "Permission granted. Continuing...",
          "internal_prompt" => "Continue with the exact authorization result.",
          "source" => "authorization_continuation",
          "authorization_continuation" => true
        }
      )
      notice = chat.chat_queued_messages.create!(
        content: {
          "_role" => "system",
          "text" => "Proposal rejected.",
          "source" => "proposal_notification",
          "acknowledgment" => "Rejected."
        }
      )

      expect {
        expect(described_class.deliver_one_if_idle!(chat)).to be true
      }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer)).once

      message = ChatMessage.where(chat_session: chat).last
      expect(message.role).to eq("system")
      expect(message.content).to include(
        "source" => "authorization_continuation",
        "authorization_continuation" => true,
        "internal_prompt" => "Continue with the exact authorization result."
      )
      expect(continuation.reload.delivered_at).to be_present
      expect(notice.reload.delivered_at).to be_nil
    end

    it "does not batch system notices across an earlier user-authored queued message" do
      user_message = enqueue_message("please handle this first")
      system_notice = chat.chat_queued_messages.create!(
        content: {
          "_role" => "system",
          "text" => "Proposal rejected.",
          "source" => "proposal_notification",
          "acknowledgment" => "Rejected."
        }
      )

      expect {
        expect(described_class.deliver_one_if_idle!(chat)).to be true
      }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer)).once

      message = ChatMessage.where(chat_session: chat).last
      expect(message.role).to eq("user")
      expect(message.content).to eq("text" => "please handle this first")
      expect(user_message.reload.delivered_at).to be_present
      expect(system_notice.reload.delivered_at).to be_nil
    end

    it "does not skip an unready goal continuation at the head to promote later system notices" do
      repository = Factories.repository(user: user)
      chat.update!(repository: repository, mode: "coding", coding_checkout_prepare_status: "queued")
      ChatGoal.create!(
        chat_session: chat,
        user: user,
        repository: repository,
        prompt: "Keep implementing",
        mode_snapshot: { "mode" => "coding", "repository_id" => repository.id }
      )
      continuation = chat.chat_queued_messages.create!(
        content: {
          "text" => "Goal continuation started.",
          "internal_prompt" => "Continue with private goal context.",
          "source" => "goal_continuation",
          "goal_continuation" => true
        }
      )
      notice = chat.chat_queued_messages.create!(
        content: {
          "_role" => "system",
          "text" => "Proposal rejected.",
          "source" => "proposal_notification",
          "acknowledgment" => "Rejected."
        }
      )
      allow(ChatWorkspace).to receive(:coding_checkout_snapshot)
        .with(instance_of(ChatSession), repository)
        .and_return(exists: true, prepare_status: "queued")

      expect {
        expect(described_class.deliver_one_if_idle!(chat)).to be false
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(continuation.reload.delivered_at).to be_nil
      expect(notice.reload.delivered_at).to be_nil
      expect(ChatMessage.where(chat_session: chat)).to be_empty
    end

    it "does not expose deferred system messages as editable queued drafts" do
      chat.chat_queued_messages.create!(
        content: {
          "_role" => "system",
          "text" => "Proposal rejected. \"Clean up\" was discarded.",
          "source" => "proposal_notification"
        }
      )

      expect(chat.reload.queued_messages_payload).to eq([])
    end

    it "does not expose deferred goal continuations as editable queued drafts" do
      chat.chat_queued_messages.create!(
        content: {
          "text" => "Goal continuation started.",
          "internal_prompt" => "Continue with private goal context.",
          "source" => "goal_continuation",
          "goal_continuation" => true
        }
      )

      expect(chat.reload.queued_messages_payload).to eq([])
    end

    it "marks the queued message as delivered after promotion" do
      queued = enqueue_message("deliver me")

      described_class.deliver_one_if_idle!(chat)

      queued.reload
      expect(queued.delivered_at).not_to be_nil
    end

    it "enqueues a ChatTurnJob after promoting the message" do
      enqueue_message

      expect {
        described_class.deliver_one_if_idle!(chat)
      }.to have_enqueued_job(ChatTurnJob)
    end

    it "promotes only one message per call even when multiple are queued" do
      enqueue_message("first")
      enqueue_message("second")

      described_class.deliver_one_if_idle!(chat)

      expect(ChatMessage.where(chat_session: chat).count).to eq(1)
      expect(ChatMessage.where(chat_session: chat).first.content["text"]).to eq("first")
    end

    it "promotes messages in FIFO order" do
      first = enqueue_message("alpha")
      second = enqueue_message("beta")

      described_class.deliver_one_if_idle!(chat)

      promoted = ChatMessage.where(chat_session: chat).first
      expect(promoted.content["text"]).to eq("alpha")
    end

    context "with a group chat" do
      let(:chat) { ChatSession.create!(user: user, conversation_kind: "group") }

      before { chat.chat_participants.create!(user: Factories.user, role: "member") }

      it "drains ordinary messages after a busy turn and starts only the first addressed turn" do
        chat.update!(turn_in_flight: true)
        enqueue_message("Checking")
        enqueue_message("Still checking")
        enqueue_message("@syrus help")
        later = enqueue_message("@syrus next")
        expect(described_class.deliver_one_if_idle!(chat)).to be(false)

        chat.update!(turn_in_flight: false)
        expect {
          expect(described_class.deliver_one_if_idle!(chat)).to be(true)
        }.to have_enqueued_job(ChatTurnJob).exactly(:once)
        messages = chat.messages.order(:id).to_a
        expect(messages.map { |message| message.content["text"] }).to eq([ "Checking", "Still checking", "@syrus help" ])
        expect(ChatTurnJob).to have_been_enqueued.with(chat.id, messages.last.id)
        expect(chat.reload).to be_turn_in_flight
        expect(chat.queued_messages.sole).to eq(later)
      end

      it "bounds queue reads and resumes quiet batches through the first mention" do
        stub_const("ChatQueuedMessagePromoter::BATCH_SIZE", 3)
        chat.update!(turn_in_flight: true)
        7.times { |index| enqueue_message("quiet #{index}") }
        enqueue_message("@syrus help")
        later = enqueue_message("@syrus next")
        chat.update!(turn_in_flight: false)

        reads = []
        capture = lambda do |*args|
          sql = args.last.fetch(:sql)
          reads << sql if sql.match?(/SELECT .* FROM .chat_queued_messages. .*ORDER BY .*LIMIT/i)
        end
        expect {
          ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
            expect(described_class.deliver_one_if_idle!(chat)).to be(true)
          end
        }.to have_enqueued_job(ChatQueuePromotionJob).with(chat.id).on_queue("chat").exactly(:once)
        expect(reads.size).to eq(1)
        expect(chat.messages.count).to eq(3)
        expect(chat.reload).not_to be_turn_in_flight
        expect(ChatTurnJob).not_to have_been_enqueued

        2.times { perform_enqueued_jobs(only: ChatQueuePromotionJob) }
        messages = chat.messages.order(:id).to_a
        expect(messages.map(&:extract_text_from_content)).to eq(Array.new(7) { |i| "quiet #{i}" } + [ "@syrus help" ])
        expect(chat.reload.queued_messages.sole).to eq(later)
        expect(ChatTurnJob).to have_been_enqueued.with(chat.id, messages.last.id).exactly(:once)
        expect(chat.reload).to be_turn_in_flight
      end

      it "rechecks admission on continuation and leaves a blocked head pending" do
        stub_const("ChatQueuedMessagePromoter::BATCH_SIZE", 1)
        enqueue_message("quiet")
        held = enqueue_message("@syrus help")
        allow(ChatQueuePromotionGates).to receive(:allow?).and_return(true, false)

        described_class.deliver_one_if_idle!(chat)
        perform_enqueued_jobs(only: ChatQueuePromotionJob)
        expect(ChatQueuePromotionGates).to have_received(:allow?).twice
        expect(chat.reload.queued_messages.sole).to eq(held)
        expect(ChatTurnJob).not_to have_been_enqueued
        expect(ChatQueuePromotionJob).not_to have_been_enqueued
      end

      it "stops after an ordinary message if a promotion gate closes" do
        enqueue_message("Checking")
        held = enqueue_message("@syrus help")
        allow(ChatQueuePromotionGates).to receive(:allow?).and_return(true, false)

        expect {
          expect(described_class.deliver_one_if_idle!(chat)).to be(true)
        }.not_to have_enqueued_job(ChatTurnJob)
        expect(chat.reload).not_to be_turn_in_flight
        expect(chat.messages.sole.content["text"]).to eq("Checking")
        expect(chat.queued_messages.sole).to eq(held)
      end

      it "promotes but does not trigger the agent for an unmentioned queued message" do
        enqueue_message("no mention here")
        expect_any_instance_of(ChatSession).to receive(:record_message_turn_state!)
          .with(instance_of(ChatMessage), trigger_turn: false)

        result = nil
        expect {
          result = described_class.deliver_one_if_idle!(chat)
        }.not_to have_enqueued_job(ChatTurnJob)

        expect(result).to be true
        expect(ChatMessage.where(chat_session: chat).count).to eq(1)
        expect(ChatMessage.where(chat_session: chat).sole.mentions).to eq([])
        expect(chat.reload).not_to be_turn_in_flight
      end

      it "triggers the agent for a queued message that mentions @syrus" do
        enqueue_message("hey @syrus")

        expect {
          described_class.deliver_one_if_idle!(chat)
        }.to have_enqueued_job(ChatTurnJob)

        expect(ChatMessage.where(chat_session: chat).sole.mentions).to contain_exactly(include("kind" => "syrus", "id" => "syrus"))
      end
    end
  end
end
