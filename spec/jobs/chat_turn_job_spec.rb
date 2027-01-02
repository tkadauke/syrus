require "rails_helper"
require "tmpdir"
require "fileutils"

RSpec.describe ChatTurnJob, :ci_only do
  let(:user) { Factories.user(claude_oauth_token: "oat-test", github_token: "ghp-test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let(:chat) { ChatSession.create!(repository: repository, user: user) }
  let(:workspace_root) { Pathname.new(Dir.mktmpdir("syrus-chat-workspace")) }
  let(:workspace_path) { workspace_root.join("chat") }
  let(:user_message) { chat.messages.create!(role: "user", content: { text: "What is the plan?" }) }

  describe "failed scoped-event delivery" do
    it "records assistant messages as output owned by this turn" do
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      turn = described_class.allocate
      turn.instance_variable_set(:@chat, chat)
      turn.instance_variable_set(:@user_message, user_message)
      turn.instance_variable_set(:@scoped_event, event)
      turn.instance_variable_set(:@current_assistant_content, [ { "type" => "text", "text" => "owned" } ])

      turn.send(:flush_current_assistant_content!)

      expect(turn.send(:scoped_event_assistant_messages).pluck(:chat_scoped_event_id, :chat_turn_message_id)).to eq([ [ event.id, user_message.id ] ])
    end

    it "does not persist output after another turn has delivered the event" do
      winner = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "winner" } ])
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      event.mark_delivered!(chat_message: winner)
      turn = described_class.allocate
      turn.instance_variable_set(:@chat, chat)
      turn.instance_variable_set(:@user_message, user_message)
      turn.instance_variable_set(:@scoped_event, event)
      turn.instance_variable_set(:@current_assistant_content, [ { "type" => "text", "text" => "late loser output" } ])

      turn.send(:flush_current_assistant_content!)

      expect(turn.send(:scoped_event_assistant_messages)).to be_empty
      expect(winner.reload).not_to be_deleted
    end

    it "removes partial assistant output before making the event retryable" do
      message = user_message
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      partial = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "partial" } ], chat_scoped_event: event, chat_turn_message: message)
      turn = described_class.allocate
      turn.instance_variable_set(:@chat, chat)
      turn.instance_variable_set(:@user_message, message)
      turn.instance_variable_set(:@scoped_event, event)

      turn.send(:fail_scoped_event_delivery!, "agent crashed")

      expect(event.reload).to have_attributes(delivery_state: "failed", delivery_error: "agent crashed")
      expect(partial.reload).to be_deleted
      expect(chat.messages.active.where(role: "assistant")).to be_empty
    end

    it "removes partial assistant output when a dismissed turn is interrupted" do
      message = user_message
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 7 }, delivery_state: "dismissed")
      partial = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "partial" } ], chat_scoped_event: event, chat_turn_message: message)
      turn = described_class.allocate
      turn.instance_variable_set(:@chat, chat)
      turn.instance_variable_set(:@user_message, message)
      turn.instance_variable_set(:@scoped_event, event)

      turn.send(:finalize_interrupted_scoped_event!)

      expect(event.reload.delivery_state).to eq("dismissed")
      expect(partial.reload).to be_deleted
    end

    it "removes only the losing turn output when another turn delivers first" do
      message = user_message
      winner = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "winner" } ])
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      loser = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "loser" } ], chat_scoped_event: event, chat_turn_message: message)
      event.mark_delivered!(chat_message: winner)
      turn = described_class.allocate
      turn.instance_variable_set(:@chat, chat)
      turn.instance_variable_set(:@user_message, message)
      turn.instance_variable_set(:@scoped_event, event)

      turn.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))

      expect(event.reload).to have_attributes(delivery_state: "delivered", chat_message_id: winner.id)
      expect(winner.reload).not_to be_deleted
      expect(loser.reload).to be_deleted
    end

    it "keeps only the final assistant message when one turn flushes output more than once" do
      message = user_message
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      preamble = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "Checking." } ], chat_scoped_event: event, chat_turn_message: message)
      response = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "The Job landed." } ], chat_scoped_event: event, chat_turn_message: message)
      turn = described_class.allocate
      turn.instance_variable_set(:@chat, chat)
      turn.instance_variable_set(:@user_message, message)
      turn.instance_variable_set(:@scoped_event, event)

      turn.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))

      expect(event.reload).to have_attributes(delivery_state: "delivered", chat_message_id: response.id)
      expect(preamble.reload).to be_deleted
      expect(response.reload).not_to be_deleted
      expect(turn.send(:scoped_event_assistant_messages).pluck(:id)).to eq([ response.id ])
    end

    it "removes output left by a crashed instance when a new instance delivers the retry" do
      crashed_message = user_message
      retry_message = chat.messages.create!(role: "system", content: { "text" => "Retry", "scoped_event_id" => 7 })
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      orphan = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "partial before crash" } ], chat_scoped_event: event, chat_turn_message: crashed_message)
      response = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "retry completed" } ], chat_scoped_event: event, chat_turn_message: retry_message)
      retried_turn = described_class.allocate
      retried_turn.instance_variable_set(:@chat, chat)
      retried_turn.instance_variable_set(:@user_message, retry_message)
      retried_turn.instance_variable_set(:@scoped_event, event)

      retried_turn.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))

      expect(event.reload).to have_attributes(delivery_state: "delivered", chat_message_id: response.id)
      expect(orphan.reload).to be_deleted
      expect(response.reload).not_to be_deleted
    end

    it "selects the completed response from its own turn when another turn wrote a newer partial" do
      first_trigger = user_message
      second_trigger = chat.messages.create!(role: "system", content: { "text" => "Concurrent retry", "scoped_event_id" => 7 })
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      first_response = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "completed response" } ], chat_scoped_event: event, chat_turn_message: first_trigger)
      second_partial = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "newer partial" } ], chat_scoped_event: event, chat_turn_message: second_trigger)
      first_turn = described_class.allocate
      first_turn.instance_variable_set(:@chat, chat)
      first_turn.instance_variable_set(:@user_message, first_trigger)
      first_turn.instance_variable_set(:@scoped_event, event)

      first_turn.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))

      expect(event.reload).to have_attributes(delivery_state: "delivered", chat_message_id: first_response.id)
      expect(first_response.reload).not_to be_deleted
      expect(second_partial.reload).to be_deleted
    end

    it "stays failed when failure cleanup wins before successful finalization locks" do
      successful_trigger = user_message
      failing_trigger = chat.messages.create!(role: "system", content: { "text" => "Concurrent turn", "scoped_event_id" => 7 })
      event_record = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      response = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "completed response" } ], chat_scoped_event: event_record, chat_turn_message: successful_trigger)
      draft = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "failing draft" } ], chat_scoped_event: event_record, chat_turn_message: failing_trigger)
      successful_event = ChatScopedEvent.find(event_record.id)
      failing_event = ChatScopedEvent.find(event_record.id)
      failing_turn = described_class.allocate
      failing_turn.instance_variable_set(:@chat, chat)
      failing_turn.instance_variable_set(:@user_message, failing_trigger)
      failing_turn.instance_variable_set(:@scoped_event, failing_event)
      successful_turn = described_class.allocate
      successful_turn.instance_variable_set(:@chat, chat)
      successful_turn.instance_variable_set(:@user_message, successful_trigger)
      successful_turn.instance_variable_set(:@scoped_event, successful_event)
      failure_interleaved = false
      allow(successful_event).to receive(:with_lock).and_wrap_original do |lock, *args, &block|
        unless failure_interleaved
          failure_interleaved = true
          failing_turn.send(:fail_scoped_event_delivery!, "concurrent turn failed")
        end
        lock.call(*args, &block)
      end

      successful_turn.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))

      expect(event_record.reload.delivery_state).to eq("failed")
      expect(event_record.delivery_error).to be_present
      expect(event_record.chat_message_id).to be_nil
      expect(response.reload).to be_deleted
      expect(draft.reload).to be_deleted
    end

    it "preserves visible delivery when successful finalization locks before failure cleanup" do
      successful_trigger = user_message
      failing_trigger = chat.messages.create!(role: "system", content: { "text" => "Concurrent turn", "scoped_event_id" => 7 })
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      response = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "completed response" } ], chat_scoped_event: event, chat_turn_message: successful_trigger)
      draft = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "failing draft" } ], chat_scoped_event: event, chat_turn_message: failing_trigger)
      successful_turn = described_class.allocate
      successful_turn.instance_variable_set(:@chat, chat)
      successful_turn.instance_variable_set(:@user_message, successful_trigger)
      successful_turn.instance_variable_set(:@scoped_event, event)
      failing_turn = described_class.allocate
      failing_turn.instance_variable_set(:@chat, chat)
      failing_turn.instance_variable_set(:@user_message, failing_trigger)
      failing_turn.instance_variable_set(:@scoped_event, event)

      successful_turn.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))
      failing_turn.send(:fail_scoped_event_delivery!, "concurrent turn failed")

      expect(event.reload).to have_attributes(delivery_state: "delivered", chat_message_id: response.id)
      expect(response.reload).not_to be_deleted
      expect(draft.reload).to be_deleted
    end

    it "removes its own draft when dismissal wins delivery finalization" do
      message = user_message
      unrelated = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "other turn" } ])
      event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 7 }, delivery_state: "enqueued")
      draft = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "draft" } ], chat_scoped_event: event, chat_turn_message: message)
      event.mark_dismissed!(reason: "no longer useful")
      turn = described_class.allocate
      turn.instance_variable_set(:@chat, chat)
      turn.instance_variable_set(:@user_message, message)
      turn.instance_variable_set(:@scoped_event, event)

      turn.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))

      expect(event.reload.delivery_state).to eq("dismissed")
      expect(draft.reload).to be_deleted
      expect(unrelated.reload).not_to be_deleted
    end
  end

  it "enqueues chat turns on the chat queue" do
    expect {
      described_class.perform_later(chat.id, user_message.id)
    }.to have_enqueued_job(described_class).with(chat.id, user_message.id).on_queue("chat")
  end

  it "does not run an agent turn for a soft-deleted chat" do
    message = user_message
    chat.update_column(:deleted_at, Time.current)
    agent_called = false
    ChatTurnJob.agent_runner = ->(**_) { agent_called = true }

    described_class.perform_now(chat.id, message.id)

    expect(agent_called).to be(false)
    expect(ChatWorkspace).not_to have_received(:ensure_root!)
  end

  it "clears loop turn state and queues the next immediate iteration at the terminal boundary" do
    loop_record = chat.chat_loops.create!(
      user: user, prompt: "keep going", cadence: "immediate", status: "active",
      expires_at: 1.day.from_now, iteration_count: 1, turn_in_flight: true
    )
    loop_message = chat.messages.create!(
      role: "system",
      content: { "text" => "Loop iteration 1 started.", "chat_loop_id" => loop_record.id }
    )
    chat.update!(turn_in_flight: true)
    job = described_class.new
    job.instance_variable_set(:@chat, chat)
    job.instance_variable_set(:@user_message, loop_message)

    job.send(:finalize_loop_turn!)

    expect(loop_record.reload).to have_attributes(turn_in_flight: false, pending_iteration: true, iteration_count: 2)
    expect(chat.chat_queued_messages.pending.count).to eq(1)
  end

  it "clears loop state without rescheduling when the chat was deleted" do
    loop_record = chat.chat_loops.create!(
      user: user, prompt: "keep going", cadence: "immediate", status: "active",
      expires_at: 1.day.from_now, iteration_count: 1, turn_in_flight: true
    )
    loop_message = chat.messages.create!(role: "system", content: { "text" => "Loop", "chat_loop_id" => loop_record.id })
    chat.update!(deleted_at: Time.current)
    job = described_class.new
    job.instance_variable_set(:@chat, chat)
    job.instance_variable_set(:@user_message, loop_message)

    job.send(:finalize_loop_turn!)

    expect(loop_record.reload).to have_attributes(turn_in_flight: false, iteration_count: 1, pending_iteration: false)
  end

  it "does not run an agent turn when deletion wins between loading and claiming the chat" do
    message = user_message
    relation = instance_double(ActiveRecord::Relation, find: chat)
    allow(ChatSession).to receive(:includes).and_return(relation)
    allow(chat).to receive(:deleted?).and_return(false)
    allow(chat).to receive(:begin_turn_for!).with(message, job_id: anything).and_return(false)

    described_class.perform_now(chat.id, message.id)

    expect(ChatWorkspace).not_to have_received(:ensure_root!)
    expect(chat).to have_received(:begin_turn_for!).with(message, job_id: anything)
  end

  describe "turn exclusivity" do
    self.use_transactional_tests = false

    def run_exclusivity_case(second_message)
      first_message = user_message
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      [ first_message, second_message ].uniq.each do |message|
        queue_job = SolidQueue::Job.create!(
          class_name: "ChatTurnJob", queue_name: "chat", priority: 0,
          arguments: { "arguments" => [ chat.id, message.id ] },
          created_at: Time.current, updated_at: Time.current
        )
        SolidQueue::ReadyExecution.find_or_create_by!(job: queue_job) do |execution|
          execution.queue_name = "chat"
          execution.priority = 0
          execution.created_at = Time.current
        end
      end
      release_first_agent = Queue.new
      running = 0
      maximum_running = 0
      invoked = []
      counter_lock = Mutex.new

      ChatTurnJob.agent_runner = ->(**_) {
        invocation, turn_message_id = counter_lock.synchronize do
          turn_message_id = chat.reload.current_turn_message_id
          invoked << turn_message_id
          running += 1
          maximum_running = [ maximum_running, running ].max
          [ invoked.length, turn_message_id ]
        end

        if invocation == 1
          process = SpawnedProcess.create!(
            kind: "agent", command: "codex exec", hostname: "worker-1", pid: 1234,
            started_at: Time.current, chat_session: chat,
            resource_attribution: { "chat_turn_message_id" => turn_message_id }
          )
          release_first_agent.pop
          process.update!(finished_at: Time.current, exit_status: 0)
        end

        counter_lock.synchronize { running -= 1 }
        result_fixture(session_id: "exclusive-turn")
      }

      cleanup = lambda do
        clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
        chat.destroy! if ChatSession.exists?(chat.id)
        repository.destroy! if Repository.exists?(repository.id)
        complete_memory_offboarding!(user) if User.exists?(user.id)
      end
      run_concurrent_writers([
        ->(barrier) do
          barrier.wait(:semaphore_lapsed)
          described_class.perform_now(chat.id, first_message.id)
        ensure
          release_first_agent << true
        end,
        ->(barrier) do
          barrier.wait(:semaphore_lapsed)
          described_class.perform_now(chat.id, second_message.id)
        ensure
          release_first_agent << true
        end
      ], timeout: 15, cleanup:) do
        expect(invoked.length).to eq(1)
        expect([ first_message.id, second_message.id ]).to include(invoked.first)
        expect(maximum_running).to eq(1)
        expect(ChatSession.find(chat.id).current_turn_message_id).to be_nil
      end
    end

    it "runs at most one agent when the queue semaphore admits two turns for one chat" do
      second_message = chat.messages.create!(
        role: "user", content: { text: "Run concurrently" }, skip_turn_trigger: true
      )

      run_exclusivity_case(second_message)
    end

    it "runs at most one agent when two queue executions deliver the same turn" do
      run_exclusivity_case(user_message)
    end

    # Regression: a retry of a crashed turn runs the same message as a new
    # ChatTurnJob while the chat still records that turn. Its own queue
    # execution counted as the turn still being live, so every retry exited
    # without running an agent and the auto-retry backed off until it gave up.
    it "runs the agent for a retry of a crashed turn the chat still records" do
      message = user_message
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      expect(chat.begin_turn_for!(message)).to be(true)
      retry_job = described_class.new(chat.id, message.id)
      queue_job = SolidQueue::Job.create!(
        class_name: "ChatTurnJob", queue_name: "chat", priority: 0, active_job_id: retry_job.job_id,
        arguments: { "job_id" => retry_job.job_id, "arguments" => [ chat.id, message.id ] },
        created_at: Time.current, updated_at: Time.current
      )
      SolidQueue::ReadyExecution.create!(job: queue_job, queue_name: "chat", priority: 0, created_at: Time.current)
      invoked = 0
      ChatTurnJob.agent_runner = ->(**_) {
        invoked += 1
        result_fixture(session_id: "retried-turn")
      }

      retry_job.perform_now

      expect(invoked).to eq(1)
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
      chat.destroy! if ChatSession.exists?(chat.id)
      repository.destroy! if Repository.exists?(repository.id)
      complete_memory_offboarding!(user) if User.exists?(user.id)
    end

    it "still refuses the turn while another queue job delivers the same message" do
      message = user_message
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      expect(chat.begin_turn_for!(message)).to be(true)
      other = SolidQueue::Job.create!(
        class_name: "ChatTurnJob", queue_name: "chat", priority: 0, active_job_id: "other-delivery",
        arguments: { "job_id" => "other-delivery", "arguments" => [ chat.id, message.id ] },
        created_at: Time.current, updated_at: Time.current
      )
      SolidQueue::ReadyExecution.create!(job: other, queue_name: "chat", priority: 0, created_at: Time.current)

      expect(ChatSession.find(chat.id).begin_turn_for!(message, job_id: "this-delivery")).to be(false)
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
      chat.destroy! if ChatSession.exists?(chat.id)
      repository.destroy! if Repository.exists?(repository.id)
      complete_memory_offboarding!(user) if User.exists?(user.id)
    end

    it "does not strand an enqueue that crosses the turn-finish idle boundary" do
      expect(chat.begin_turn_for!(user_message)).to be(true)
      stale_chat = ChatSession.find(chat.id)
      finisher = described_class.new
      finisher.instance_variable_set(:@chat, chat)
      finisher.instance_variable_set(:@user_message, user_message)
      allow(finisher).to receive(:finalize_plugin_workspace!)
      allow(finisher).to receive(:finalize_plugin_turns!)
      allow(finisher).to receive(:finalize_loop_turn!)
      allow(finisher).to receive(:clear_stop_request_and_broadcast_controls!)
      allow(ChatGoalIterationAuditor).to receive(:after_turn!)

      controller = Api::V1::App::ChatsController.new
      allow(controller).to receive(:find_chat_session).and_return(stale_chat)
      allow(controller).to receive(:message_text).and_return("queued at idle")
      allow(controller).to receive(:message_has_attachments?).and_return(false)
      allow(controller).to receive(:message_content).and_return({ "text" => "queued at idle" })
      allow(controller).to receive(:performed?).and_return(false)
      allow(controller).to receive(:params).and_return(ActionController::Parameters.new)
      allow(controller).to receive(:first_user_message).and_return(nil)
      allow(controller).to receive(:chat_mutation_payload).and_return({})
      allow(controller).to receive(:render)

      finished = Queue.new
      cleanup = lambda do
        chat.destroy! if ChatSession.exists?(chat.id)
        repository.destroy! if Repository.exists?(repository.id)
        complete_memory_offboarding!(user) if User.exists?(user.id)
      end
      run_concurrent_writers([
        ->(_barrier) do
          Current.api_user = user
          finished.pop
          controller.send(:enqueue_message)
        ensure
          Current.reset
        end,
        ->(_barrier) do
          finisher.send(:finalize_turn!)
          finished << true
        end
      ], cleanup:) do
        queued = ChatQueuedMessage.where(chat_session: chat).sole
        expect(queued.delivered_at).to be_present
        expect(ChatSession.find(chat.id).queued_messages).to be_empty
        expect(ChatMessage.where(chat_session: chat)
          .where("json_extract(content, '$.text') = ?", "queued at idle").count).to eq(1)
      end
    end
  end

  it "sizes persistent chat MCP invocation tokens to the agent turn ceiling" do
    job = described_class.new
    job.instance_variable_set(:@chat, chat)
    job.instance_variable_set(:@user_message, user_message)
    decision = instance_double("AgentProviders::Base::McpTransportDecision", daemon_identity: { "worker_id" => "worker-chat" })

    expect(McpInvocationContext).to receive(:issue_for_chat).with(
      chat,
      worker_id: "worker-chat",
      current_message: user_message,
      scoped_event_id: nil,
      tier: "essential",
      provider: chat.effective_chat_provider,
      expires_in: AgentInvocation::DEFAULT_TIMEOUT_SECONDS.seconds
    ).and_return("token")

    expect(job.send(:mint_chat_invocation_context_token, decision, tier: "essential")).to eq("token")
  end

  it "keeps the stdio fallback MCP token valid for the turn ceiling but rejects it after the turn ends" do
    job = described_class.new
    job.instance_variable_set(:@chat, chat)
    job.instance_variable_set(:@user_message, user_message)
    fallback = instance_double("ChatMcpStdioFallback::Server", identity: { worker_id: "worker-chat" })
    token = travel_to(10.minutes.ago) do
      job.send(:mint_chat_stdio_fallback_token, fallback, tier: "essential")
    end

    resolved = McpInvocationContext.resolve(token, worker_id: "worker-chat")

    expect(resolved.current_message_id).to eq(user_message.id)
    chat.messages.create!(role: "assistant", content: { "text" => "done" })
    expect(Rails.logger).to receive(:warn).with(a_string_matching(/TurnEnded/))
    expect { McpInvocationContext.resolve(token, worker_id: "worker-chat") }
      .to raise_error(McpInvocationContext::TurnEnded, /message #{user_message.id} is no longer active/)
  end

  before do
    ChatTurnJob.agent_runner = nil
    allow(ChatWorkspace).to receive(:path_for).and_call_original
    allow(ChatWorkspace).to receive(:path_for).with(chat).and_return(workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(chat).and_return(workspace_path)
  end

  after do
    ChatTurnJob.agent_runner = nil
    ChatMcpStdioFallback.reset_for_test!
    FileUtils.rm_rf(workspace_root)
  end

  def enable_walkthroughs!(enabled: true)
    PluginRecord.find_or_create_by!(name: "video_walkthroughs").update!(enabled: enabled, disableable: true)
  end

  it "does not start a queued turn after its chat was soft-deleted" do
    message = user_message
    chat.soft_delete_by!(user)
    called = false
    ChatTurnJob.agent_runner = ->(**_) { called = true; result_fixture(session_id: "s1") }

    described_class.perform_now(chat.id, message.id)

    expect(called).to eq(false)
    expect(chat.reload.turn_in_flight?).to eq(false)
    expect(chat.messages.where.not(role: "user")).to be_empty
  end

  it "pauses an interrupted loop without replaying the iteration on restore" do
    loop_record = chat.chat_loops.create!(user:, prompt: "keep going", cadence: "immediate",
      status: "active", expires_at: 1.day.from_now)
    ChatLoopScheduler.fire!(loop_record)
    expect(loop_record.reload.turn_in_flight?).to be(true)
    iteration = chat.messages.last
    chat.soft_delete_by!(user)
    chat.restore_from_archive!
    described_class.perform_now(chat.id, iteration.id)
    expect(loop_record.reload).to have_attributes(status: "paused", turn_in_flight: false, iteration_count: 1)
    expect(chat.messages.last).to eq(iteration)
    loop_record.resume!
    expect(loop_record.reload.iteration_count).to eq(2)
  end

  it "discards late output and queued retries across an archive and restore" do
    message = user_message
    ChatTurnJob.agent_runner = ->(**kwargs) {
      chat.soft_delete_by!(user)
      chat.restore_from_archive!
      kwargs.fetch(:log_sink).call("late output", kind: "assistant_text")
      result_fixture(session_id: "s1", final_text: "late output")
    }
    described_class.perform_now(chat.id, message.id)
    expect(chat.reload.archived_through_message_id).to eq(message.id)
    ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s2", final_text: "retry") }
    described_class.perform_now(chat.id, message.id)
    expect(chat.reload.turn_in_flight?).to be(false)
    expect(chat.messages.where.not(role: "user")).to be_empty
    expect(chat.provider_session).to be_nil
  end

  it "stops without writing agent output when the chat is deleted during invocation" do
    ChatTurnJob.agent_runner = ->(**kwargs) {
      chat.soft_delete_by!(user)
      kwargs.fetch(:log_sink).call("late output", kind: "assistant_text")
      result_fixture(session_id: "s1", final_text: "late output")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(chat.reload.turn_in_flight?).to eq(false)
    expect(chat.messages.where.not(role: "user")).to be_empty
    expect(chat.provider_session).to be_nil
  end

  def enable_coding_mode!(enabled: true)
    feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
      record.category = "Labs"
      record.name = "Coding Mode"
    end
    feature.update!(enabled: enabled)
  end

  it "calls ensure_coding_checkout! instead of refreshing repository checkouts in coding mode" do
    enable_coding_mode!
    chat.update!(mode: "coding")
    ensure_called = false
    refresh_called = false
    allow(ChatWorkspace).to receive(:ensure_coding_checkout!) do
      ensure_called = true
    end
    allow(ChatWorkspace).to receive(:attach_repository!) do
      refresh_called = true
    end
    ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s1") }

    described_class.perform_now(chat.id, user_message.id)

    expect(ensure_called).to eq(true)
    expect(refresh_called).to eq(false)
  end

  it "calls refresh for attached repositories in planning mode, not ensure_coding_checkout!" do
    ensure_called = false
    allow(ChatWorkspace).to receive(:ensure_coding_checkout!) { ensure_called = true }
    FileUtils.mkdir_p(ChatWorkspace.repo_path_for(chat, repository).join(".git"))
    allow(ChatWorkspace).to receive(:attach_repository!)
    ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s1") }

    described_class.perform_now(chat.id, user_message.id)

    expect(ensure_called).to eq(false)
  end

  it "logs a warning and continues when ensure_coding_checkout! fails in coding mode" do
    enable_coding_mode!
    chat.update!(mode: "coding")
    allow(ChatWorkspace).to receive(:ensure_coding_checkout!).and_raise(StandardError, "clone failed")
    allow(Rails.logger).to receive(:warn)
    ran_agent = false
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      ran_agent = true
      result_fixture(session_id: "s1")
    }

    expect { described_class.perform_now(chat.id, user_message.id) }.not_to raise_error

    expect(ran_agent).to eq(true)
    expect(Rails.logger).to have_received(:warn).with(
      /coding checkout setup failed for chat ##{chat.id}: StandardError: clone failed/
    )
    expect(received[:prompt]).to include("Checkout setup warning")
    expect(received[:prompt]).to include("StandardError: clone failed")
  end

  it "exposes the chat session via a thread-local while the agent invocation runs, and clears it afterward" do
    observed = nil
    ChatTurnJob.agent_runner = ->(**_) {
      observed = Thread.current[:syrus_current_chat_session]
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(observed).to eq(chat)
    expect(Thread.current[:syrus_current_chat_session]).to be_nil
  end

  it "continues a long active goal after a normal progress response without operator input" do
    goal = chat.chat_goals.create!(prompt: "Complete the long QA review")
    continuation = chat.messages.create!(
      role: "system",
      content: {
        "text" => "Goal continuation started.",
        "internal_prompt" => "Review the next QA area.",
        "source" => "goal_continuation",
        "goal_continuation" => true,
        "chat_goal_id" => goal.id,
        "iteration" => 1
      }
    )
    ChatTurnJob.agent_runner = ->(**kwargs) {
      kwargs.fetch(:log_sink).call("The first QA area is complete; continuing with the remaining areas.", kind: "assistant_text")
      result_fixture(session_id: "qa-goal-session")
    }

    described_class.perform_now(chat.id, continuation.id)

    expect(goal.reload).to be_active
    expect(chat.scoped_events.where(source_kind: "goal_turn_finished").count).to eq(1)
    next_turn = chat.messages.where(role: "system").order(:id).last
    expect(next_turn.content).to include(
      "source" => "goal_continuation",
      "goal_continuation" => true,
      "chat_goal_id" => goal.id,
      "iteration" => 1
    )
    expect(next_turn.id).not_to eq(continuation.id)
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, next_turn.id).once
  end

  it "uses one agent for multiple spawned processes across separate turns in the same chat session" do
    stub_claude_process(session_ids: %w[chat-agent-turn-1 chat-agent-turn-2])

    described_class.perform_now(chat.id, user_message.id)
    follow_up = chat.messages.create!(role: "user", content: { text: "And then?" })
    described_class.perform_now(chat.id, follow_up.id)

    agent_processes = SpawnedProcess.where(chat_session: chat, kind: "agent").order(:id)
    expect(agent_processes.size).to eq(2)
    expect(agent_processes.map(&:agent_id).uniq).to eq([ Agent.find_by!(resumable: chat).id ])
    expect(Agent.where(resumable: chat).count).to eq(1)
  end

  it "resolves one chat agent when first-turn invocations race" do
    captured_agents = Queue.new
    existing = nil
    first_call_entered = Queue.new
    release_first_call = Queue.new
    first_call_created = Queue.new
    second_call_entered = Queue.new
    # Creating the chat (in `before`) already made its Agent. The race is
    # about a chat that has none yet: left in place, the first invocation's
    # create! collides, returns the existing row through the rescue without
    # signalling first_call_created, and the second invocation waits forever.
    Agent.where(resumable: chat).delete_all
    original_create = Agent.method(:create!)
    create_calls = Queue.new

    allow(Agent).to receive(:create!) do |attributes|
      create_calls << true

      if create_calls.size == 1
        first_call_entered << true
        release_first_call.pop
        existing = original_create.call(attributes)
        first_call_created << true
        existing
      else
        second_call_entered << true
        first_call_created.pop
        raise ActiveRecord::RecordNotUnique.new("index_agents_on_resumable")
      end
    end
    allow(ProcessRunner).to receive(:new) do |**kwargs|
      captured_agents << kwargs[:agent]
      instance_double(
        ProcessRunner,
        run: ProcessRunner::Result.new(
          exit_status: 0, timed_out: false, stopped: false, silent_timed_out: false,
          operator_killed: false, aliveness_failed: false, duration_s: 1.0, spawned_process_id: nil
        )
      )
    end

    invoke = lambda do
      Thread.current[:syrus_current_chat_session] = chat
      ClaudeInvocation.new(workspace_path, prompt: "P", oauth_token: "x").run
    ensure
      Thread.current[:syrus_current_chat_session] = nil
    end

    first = Thread.new { invoke.call }
    first_call_entered.pop
    second = Thread.new { invoke.call }
    second_call_entered.pop
    release_first_call << true
    [ first, second ].each(&:value)

    agents = 2.times.map { captured_agents.pop }
    expect(agents).to all(eq(existing))
    expect(Agent.where(resumable: chat).count).to eq(1)
  end

  it "uses the hidden internal prompt for goal continuation system messages" do
    message = chat.messages.create!(
      role: "system",
      content: {
        "text" => "Goal continuation started.",
        "internal_prompt" => "Continue with the full goal event payload.",
        "source" => "goal_continuation",
        "goal_continuation" => true
      }
    )
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, message.id)

    expect(received[:prompt]).to include("Continue with the full goal event payload.")
    expect(received[:prompt]).not_to include("Goal continuation started.")
  end

  it "clears the chat session thread-local even when the turn raises" do
    ChatTurnJob.agent_runner = ->(**_) { raise StandardError, "boom" }

    # ChatTurnJob declares `discard_on StandardError`, so ActiveJob swallows
    # the exception here rather than re-raising it — just confirm the
    # thread-local cleanup in `ensure` still ran.
    described_class.perform_now(chat.id, user_message.id)

    expect(Thread.current[:syrus_current_chat_session]).to be_nil
  end

  it "preserves the invocation result when reporting a post-launch exception" do
    lifecycle = Class.new(ChatTurnLifecycles::Default) do
      def after_execution(result: nil, exception: nil); end
    end.new(chat_session: chat, user_message: user_message)
    result = result_fixture(session_id: "s1")
    allow(lifecycle).to receive(:after_execution)
    allow(ChatTurnLifecycles).to receive(:for).and_return(lifecycle)
    allow_any_instance_of(ChatSession).to receive(:record_turn_usage!).and_raise(ActiveRecord::Deadlocked, "late persistence failure")
    ChatTurnJob.agent_runner = ->(**_) { result }

    described_class.perform_now(chat.id, user_message.id)

    expect(lifecycle).to have_received(:after_execution).with(result: result).once
    expect(lifecycle).to have_received(:after_execution)
      .with(result: result, exception: instance_of(ActiveRecord::Deadlocked)).once
  end

  it "notifies the lifecycle only after the turn is claimed" do
    lifecycle = Class.new(ChatTurnLifecycles::Default) do
      def turn_started!; end
    end.new(chat_session: chat, user_message: user_message)
    allow(lifecycle).to receive(:turn_started!)
    allow(ChatTurnLifecycles).to receive(:for).and_return(lifecycle)
    ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s1") }

    described_class.perform_now(chat.id, user_message.id)

    expect(lifecycle).to have_received(:turn_started!).once
  end

  it "updates coding_checkout_uncommitted after the turn when there are uncommitted changes" do
    enable_coding_mode!
    chat.update!(mode: "coding", coding_checkout_branch: "syrus-chat-#{chat.id}")
    path = ChatWorkspace.repo_path_for(chat, repository)
    allow(ChatWorkspace).to receive(:ensure_coding_checkout!)
    allow(ChatWorkspace).to receive(:repo_path_for).with(chat, repository).and_return(path)
    allow(ChatWorkspace).to receive(:uncommitted_changes?).with(path).and_return(true)
    allow(AppEvents).to receive(:broadcast)
    ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s1") }

    described_class.perform_now(chat.id, user_message.id)

    expect(chat.reload.coding_checkout_uncommitted).to eq(true)
  end

  it "does not update coding_checkout_uncommitted when state has not changed" do
    enable_coding_mode!
    chat.update!(mode: "coding", coding_checkout_branch: "syrus-chat-#{chat.id}", coding_checkout_uncommitted: false)
    path = ChatWorkspace.repo_path_for(chat, repository)
    allow(ChatWorkspace).to receive(:ensure_coding_checkout!)
    allow(ChatWorkspace).to receive(:repo_path_for).with(chat, repository).and_return(path)
    allow(ChatWorkspace).to receive(:uncommitted_changes?).with(path).and_return(false)
    update_columns_called = false
    allow(chat).to receive(:update_columns).and_wrap_original do |original, **attrs|
      update_columns_called = true if attrs.key?(:coding_checkout_uncommitted)
      original.call(**attrs)
    end
    ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s1") }

    described_class.perform_now(chat.id, user_message.id)

    expect(update_columns_called).to eq(false)
  end

  it "skips coding checkout state update when chat has no coding_checkout_branch" do
    enable_coding_mode!
    chat.update!(mode: "coding")
    allow(ChatWorkspace).to receive(:ensure_coding_checkout!)
    allow(ChatWorkspace).to receive(:uncommitted_changes?)
    ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s1") }

    described_class.perform_now(chat.id, user_message.id)

    expect(ChatWorkspace).not_to have_received(:uncommitted_changes?)
  end

  describe "skill slash-command invocation guidance" do
    let(:user_message) { chat.messages.create!(role: "user", content: { text: "/investigate question=why?" }) }

    before do
      stub_repository_content(repository, files: {})
    end

    it "persists the coding_mode_required guidance with a structured skill_invocation marker and does not invoke the agent" do
      agent_called = false
      ChatTurnJob.agent_runner = ->(**_) { agent_called = true; result_fixture(session_id: "s1") }

      described_class.perform_now(chat.id, user_message.id)

      expect(agent_called).to eq(false)
      message = chat.messages.where(role: "system").order(:id).last
      expect(message.content["text"]).to include("Coding Mode")
      expect(message.content["skill_invocation"]).to eq("status" => "coding_mode_required")
    end

    it "persists the unknown_skill guidance with a structured skill_invocation marker" do
      unknown_message = chat.messages.create!(role: "user", content: { text: "/does-not-exist foo=bar" })
      ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s1") }

      described_class.perform_now(chat.id, unknown_message.id)

      message = chat.messages.where(role: "system").order(:id).last
      expect(message.content["text"]).to include("/does-not-exist")
      expect(message.content["skill_invocation"]).to eq("status" => "unknown_skill")
    end

    it "persists the invalid_args guidance with a structured skill_invocation marker" do
      invalid_message = chat.messages.create!(role: "user", content: { text: "/investigate" })
      ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s1") }

      described_class.perform_now(chat.id, invalid_message.id)

      message = chat.messages.where(role: "system").order(:id).last
      expect(message.content["text"]).to include("valid arguments")
      expect(message.content["skill_invocation"]).to eq("status" => "invalid_args")
    end

    it "persists malformed repo-local skill guidance instead of failing the turn" do
      stub_repository_content(repository, files: {
        ".syrus/skills/investigate/SKILL.md" => "---\nname: :investigate\n---\nBody."
      })
      agent_called = false
      ChatTurnJob.agent_runner = ->(**_) { agent_called = true; result_fixture(session_id: "s1") }

      described_class.perform_now(chat.id, user_message.id)

      expect(agent_called).to eq(false)
      message = chat.messages.where(role: "system").order(:id).last
      expect(message.content["text"]).to include("skill definition could not be loaded", "YAML parse error")
      expect(message.content["skill_invocation"]).to eq("status" => "invalid_skill")
    end
  end

  it "does not inject the coding mode section when the feature flag is off (planning mode chat)" do
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:prompt]).not_to include("## Coding Mode")
    expect(received[:prompt]).not_to include("You are operating in **Coding Mode**")
    expect(received[:prompt]).not_to include("complete_implement_step")
  end

  it "does not inject the coding mode section for a planning-mode chat even when the flag is on" do
    enable_coding_mode!
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:prompt]).not_to include("## Coding Mode")
    expect(received[:prompt]).not_to include("You are operating in **Coding Mode**")
  end

  it "injects the coding mode section when the flag is on and the chat is in coding mode" do
    enable_coding_mode!
    chat.update!(mode: "coding")
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:prompt]).to include("Coding Mode")
    expect(received[:prompt]).to include("implement code")
    expect(received[:prompt]).to include("complete_implement_step")
    expect(received[:prompt]).to include("recommend handing off through the")
    expect(received[:prompt]).to include("checkout remains at the submitted HEAD")
    expect(received[:prompt]).to include("grader")
    expect(received[:prompt]).to include("You are Syrus Chat in Coding Mode")
    expect(received[:prompt]).to include("The Coding Mode checkout identified below is writable")
    expect(received[:prompt]).not_to include("embedded research and planning assistant")
    expect(received[:prompt]).not_to include("NOT to make code changes yourself")
    expect(received[:prompt]).not_to include("Attached repository checkouts are READ-ONLY for you")
    expect(received[:prompt]).not_to include("must NEVER use\nWrite, Edit, or Bash")
    expect(received[:prompt]).not_to include("No\ncommit or push tool is available")
    expect(received[:prompt]).not_to include("What \"proposing\" means:")
    expect(received[:prompt]).not_to include("The durable products of this session are proposals")
    expect(received[:prompt]).not_to include("propose a Syrus Job or Epic and wait")
  end

  it "includes the workspace root and attached job context in the coding mode prompt" do
    enable_coding_mode!
    job = Factories.job_record(user: user, repository: repository, issue_title: "Add widget API",
                               branch_name: "syrus/direct-999")
    chat.chat_attachments.create!(attachable: job)
    chat.update!(
      mode: "coding",
      coding_checkout_branch: "main",
      coding_checkout_prepare_status: "queued"
    )

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:prompt]).to include(workspace_path.to_s)
    expect(received[:prompt]).to include("Checkout path: `#{workspace_path.join('repositories', 'acme', 'widgets')}`")
    expect(received[:prompt]).to include("Current branch: `main`")
    expect(received[:prompt]).to include("Current ref: `(unknown)`")
    expect(received[:prompt]).to include("Default branch: `main`")
    expect(received[:prompt]).to include("Prep status: queued")
    expect(received[:prompt]).to include("syrus/direct-999")
    expect(received[:prompt]).to include("Add widget API")
    expect(received[:prompt]).to include(job.id.to_s)
  end

  it "orients the agent to its walkthrough tools (not an analysis dump) for a walkthrough message" do
    enable_walkthroughs!
    walkthrough = VideoWalkthroughs::Walkthrough.new(
      chat_session: chat, user: user, content_type: "video/mp4", byte_size: 10,
      duration_seconds: 101, title: "run", state: "analyzed",
      analysis: { "summary" => "s", "issues" => [], "open_questions" => [] }
    ).tap do |w|
      w.file.attach(io: StringIO.new("mp4"), filename: "w.mp4", content_type: "video/mp4")
      w.save!
    end
    message = chat.messages.create!(
      role: "user",
      content: { "text" => "watch save", "video_walkthrough_id" => walkthrough.id, "source" => "walkthrough" }
    )

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, message.id)

    expect(received[:prompt]).to include("get_walkthrough_analysis(walkthrough_id: #{walkthrough.id})")
    expect(received[:prompt]).to include("The operator's note with the video: watch save")
    expect(received[:prompt]).to include("propose an Epic")
    # The analysis itself is NOT dumped into the prompt — the agent pulls it.
    expect(received[:prompt]).not_to include("## Narration transcript")
  end

  it "treats a walkthrough message as a plain note when the labs flag is off" do
    enable_walkthroughs!(enabled: false)
    walkthrough = VideoWalkthroughs::Walkthrough.new(
      chat_session: chat, user: user, content_type: "video/mp4", byte_size: 10,
      duration_seconds: 101, title: "run", state: "analyzed",
      analysis: { "summary" => "s", "issues" => [], "open_questions" => [] }
    ).tap do |w|
      w.file.attach(io: StringIO.new("mp4"), filename: "w.mp4", content_type: "video/mp4")
      w.save!
    end
    message = chat.messages.create!(
      role: "user",
      content: { "text" => "watch save", "video_walkthrough_id" => walkthrough.id, "source" => "walkthrough" }
    )

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, message.id)

    # No orientation toward tools the sidecar no longer advertises.
    expect(received[:prompt]).not_to include("get_walkthrough_analysis")
    expect(received[:prompt]).to include("watch save")
  end

  it "runs a first turn with the chat system prompt, MCP config, no max-turns, and captures output" do
    # A real, writable data root: the turn creates directories under it before
    # the agent starts. A fixed production path (/home/rails/.syrus) only
    # existed in the worker image, so the example failed on every other host
    # -- GitHub's runners included -- before the agent was ever invoked.
    data_root = Dir.mktmpdir("syrus-chat-turn-data-root")
    host_env = {
      "SYRUS_APP_HOST" => "syrus.example.test",
      "SYRUS_ALLOWED_HOSTS" => "syrus.example.test,syrus.internal.test",
      "SYRUS_ASSUME_SSL" => "true",
      "SYRUS_FORCE_SSL" => "true",
      "SYRUS_SQLITE" => "1",
      "SYRUS_DATA_ROOT" => data_root,
      "BUNDLE_PATH" => "/usr/local/bundle",
      "PATH" => "/opt/ruby/bin:/usr/local/bin:/usr/bin:/bin"
    }
    secret_env = {
      "RAILS_MASTER_KEY" => "deadbeef",
      "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY" => "primary",
      "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY" => "deterministic",
      "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT" => "salt",
      "DATABASE_URL" => "mysql2://syrus:secret@syrus-mysql/syrus_production",
      "SYRUS_DATABASE_PASSWORD" => "database-password",
      "S3_ACCESS_KEY_ID" => "ak",
      "S3_SECRET_ACCESS_KEY" => "sk",
      "SYRUS_GIT_MIRROR_TOKEN" => "mirror-token"
    }
    env_values = host_env.merge(secret_env)
    saved = ENV.to_h.slice(*env_values.keys)
    env_values.each { |key, value| ENV[key] = value }
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      config = JSON.parse(File.read(kwargs[:mcp_config]))
      essential = config.dig("mcpServers", "syrus-chat-sidecar")
      deferred = config.dig("mcpServers", "syrus-chat-deferred-sidecar")
      expect(essential["command"]).to eq(Rails.root.join("bin/syrus-mcp-proxy").to_s)
      expect(essential["args"]).to eq([])
      expect(essential.dig("env", "SYRUS_MCP_PROXY_URL")).to match(%r{\Ahttp://127\.0\.0\.1:\d+/mcp\z})
      expect(essential.dig("env", "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")).to be_present
      expect(essential["env"]).to include(host_env)
      expect(essential["env"]).to include("GEM_HOME" => "/usr/local/bundle", "GEM_PATH" => "/usr/local/bundle")
      expect(essential["env"]).not_to include(*secret_env.keys)
      expect(essential["env"].values).not_to include(*secret_env.values)
      expect(essential["alwaysLoad"]).to eq(true)
      expect(deferred["command"]).to eq(Rails.root.join("bin/syrus-mcp-proxy").to_s)
      expect(deferred["args"]).to eq([])
      expect(deferred.dig("env", "SYRUS_MCP_PROXY_URL")).to eq(essential.dig("env", "SYRUS_MCP_PROXY_URL"))
      expect(deferred.dig("env", "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")).to be_present
      expect(deferred.dig("env", "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")).not_to eq(essential.dig("env", "SYRUS_MCP_PROXY_INVOCATION_CONTEXT"))
      expect(deferred["env"]).not_to include(*secret_env.keys)
      expect(deferred["env"].values).not_to include(*secret_env.values)
      expect(deferred["alwaysLoad"]).to eq(false)

      kwargs[:log_sink].call("Here is the shape of it.", kind: "assistant_text")
      kwargs[:log_sink].call(
        "● propose_job(...)",
        kind: "tool_call",
        tool_name: "propose_job",
        tool_input: { "repo" => repository.slug, "title" => "T", "description" => "b" },
        tool_use_id: "toolu_abc123"
      )
      kwargs[:log_sink].call(
        "  Job drafted",
        kind: "tool_result",
        tool_name: "propose_job",
        tool_result_content: [ { "type" => "text", "text" => "Job drafted" } ],
        tool_result_error: false,
        tool_use_id: "toolu_abc123"
      )
      result_fixture(
        session_id: "chat-session-1",
        transcript_jsonl: "{\"type\":\"system\"}\n",
        cost_usd: 0.004321,
        input_tokens: 12,
        output_tokens: 5
      )
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:workspace_path]).to eq(workspace_path.to_s)
    expect(received[:prompt]).to include("You are Syrus Chat")
    expect(received[:prompt]).to include("What is the plan?")
    expect(received[:resume_session_id]).to be_nil
    expect(received[:max_turns]).to be_nil
    expect(received[:disallowed_tools]).to eq(%w[Write Edit MultiEdit NotebookEdit AskUserQuestion])
    expect(received[:image_paths]).to eq([])
    expect(received[:file_paths]).to eq([])

    expect(chat.messages.order(:created_at).pluck(:role)).to eq(
      [ "user", "assistant", "tool_use", "tool_result" ]
    )
    expect(chat.reload.cumulative_input_tokens).to eq(12)
    expect(chat.cumulative_output_tokens).to eq(5)
    expect(chat.cumulative_cost).to eq(BigDecimal("0.004321"))
    expect(chat.last_message_at).to be_present

    session = chat.provider_session
    expect(session).to have_attributes(
      resumable: chat,
      provider: "claude",
      session_id: "chat-session-1",
      transcript_jsonl: "{\"type\":\"system\"}\n",
      normalized_messages: []
    )
  ensure
    env_values&.keys&.each { |key| ENV.delete(key) }
    saved&.each { |key, value| ENV[key] = value }
    FileUtils.rm_rf(data_root) if data_root
  end

  it "reports a chat_startup.mcp_config_write phase when performance logging is enabled" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    allow(PerformanceLogging).to receive(:slow_phase_threshold_ms).and_return(0.0)
    # A zero threshold makes every phase (plugin registry lookups included)
    # emit an event; disable the per-minute sampler so the many unrelated
    # events cannot rate-limit away the one under test.
    stub_const("Observability::EventSink::PERFORMANCE_RATE_LIMIT_PER_MINUTE", 0)
    PerformanceLogging::Store.clear!
    ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "chat-session-1") }

    described_class.perform_now(chat.id, user_message.id)

    event = PerformanceLogging::Store.recent.find { |e| e["phase"] == "chat_startup.mcp_config_write" }
    expect(event["metadata"]).to include("chat_session_id" => chat.id.to_s)
  ensure
    PerformanceLogging::Store.clear!
  end

  it "backfills sidechain metadata onto ChatMessage rows created live for a subagent's nested tool calls" do
    ChatTurnJob.agent_runner = ->(**kwargs) {
      # Claude Code streams a subagent's own tool calls live today, same as
      # any other tool call, with no sidechain marker -- this is exactly the
      # bug the Epic describes: a nested Read call interleaved with the
      # still-open outer Agent tool_use/tool_result pair.
      kwargs[:log_sink].call("● Agent(...)", kind: "tool_call", tool_name: "Agent", tool_input: {}, tool_use_id: "toolu_agent1")
      kwargs[:log_sink].call("● Read(...)", kind: "tool_call", tool_name: "Read", tool_input: { file_path: "/foo" }, tool_use_id: "sub_read1")
      kwargs[:log_sink].call(
        "  file contents", kind: "tool_result", tool_name: "Read",
        tool_result_content: [ { "type" => "text", "text" => "file contents" } ],
        tool_result_error: false, tool_use_id: "sub_read1"
      )
      kwargs[:log_sink].call(
        "  Agent done", kind: "tool_result", tool_name: "Agent",
        tool_result_content: [ { "type" => "text", "text" => "done" } ],
        tool_result_error: false, tool_use_id: "toolu_agent1"
      )

      # The post-turn transcript (what ClaudeTranscript/normalized_messages_for
      # parse) carries the sidechain marker + spawning tool_use id for the
      # nested calls -- in production this comes from merging the sibling
      # subagents/*.jsonl file (see ChatProviders::Claude#session_capture);
      # inlined directly here to unit-test the backfill independent of that.
      transcript = [
        { "type" => "assistant", "message" => { "content" => [
          { "type" => "tool_use", "name" => "Agent", "input" => {}, "id" => "toolu_agent1" }
        ] } },
        { "type" => "assistant", "isSidechain" => true, "parentToolUseId" => "toolu_agent1", "message" => { "content" => [
          { "type" => "tool_use", "name" => "Read", "input" => { "file_path" => "/foo" }, "id" => "sub_read1" }
        ] } },
        { "type" => "user", "isSidechain" => true, "parentToolUseId" => "toolu_agent1", "message" => { "content" => [
          { "type" => "tool_result", "tool_use_id" => "sub_read1", "content" => "file contents" }
        ] } },
        { "type" => "user", "message" => { "content" => [
          { "type" => "tool_result", "tool_use_id" => "toolu_agent1", "content" => "done" }
        ] } }
      ].map(&:to_json).join("\n")

      result_fixture(session_id: "chat-session-sidechain", transcript_jsonl: "#{transcript}\n")
    }

    described_class.perform_now(chat.id, user_message.id)

    outer_use = chat.messages.find_by(role: "tool_use", tool_use_id: "toolu_agent1")
    outer_result = chat.messages.find_by(role: "tool_result", tool_use_id: "toolu_agent1")
    nested_use = chat.messages.find_by(role: "tool_use", tool_use_id: "sub_read1")
    nested_result = chat.messages.find_by(role: "tool_result", tool_use_id: "sub_read1")

    expect(outer_use).to have_attributes(sidechain: false, parent_tool_use_id: nil)
    expect(outer_result).to have_attributes(sidechain: false, parent_tool_use_id: nil)
    expect(nested_use).to have_attributes(sidechain: true, parent_tool_use_id: "toolu_agent1")
    expect(nested_result).to have_attributes(sidechain: true, parent_tool_use_id: "toolu_agent1")
  end

  it "includes attached Epic context in the first-turn prompt" do
    epic = Factories.epic(
      user: user,
      repository: repository,
      title: "Stabilize the aqueduct",
      description: "Make the water arrive where the Romans insisted it should."
    )
    child = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_title: "Seal the northern arch",
      state: "queued"
    )
    chat.chat_attachments.create!(attachable: epic)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:prompt]).to include("Attached context:")
    expect(received[:prompt]).to include("#{epic.slug}: Stabilize the aqueduct")
    expect(received[:prompt]).to include("Make the water arrive")
    expect(received[:prompt]).to include("#{child.slug}: Seal the northern arch")
    expect(received[:prompt]).to include("Use `read_epic` with id #{epic.id}")
  end

  it "includes elaboration guidance on resumed turns after read_epic activation" do
    epic = Factories.epic(
      user: user,
      repository: repository,
      title: "PO backlog export",
      description: "Customers need CSV exports.",
      state: "backlog"
    )
    chat.messages.create!(role: "user", content: { "text" => "Inspect the Epic." })
    chat.messages.create!(
      role: "tool_result",
      tool_name: "read_epic",
      content: {
        "result" => [
          {
            "type" => "text",
            "text" => JSON.generate("epic" => { "id" => epic.id, "state" => "backlog" }, "child_jobs" => [])
          }
        ]
      }
    )
    chat.create_provider_session!(provider: "claude", session_id: "previous-session", transcript_jsonl: "{}\n")
    next_message = chat.messages.create!(role: "user", content: { "text" => "What should we ask next?" })

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "previous-session", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, next_message.id)

    expect(received[:resume_session_id]).to eq("previous-session")
    expect(received[:prompt]).to include("Developer elaboration mode: active for #{epic.slug}")
    expect(received[:prompt]).to include("## Developer Epic Elaboration Mode")
    expect(received[:prompt]).to include("Propose `update_epic` with a technically enriched description before proposing any Jobs")
    expect(received[:prompt]).to include("referencing the existing Epic with `epic_id: #{epic.id}`")
    expect(received[:prompt]).to include("What should we ask next?")
  end

  def stored_attachment(name:, mime_type:, bytes:)
    attachment = chat.chat_file_attachments.build(name: name, mime_type: mime_type, byte_size: bytes.bytesize, checksum: "pending")
    attachment.file.attach(io: StringIO.new(bytes), filename: name, content_type: mime_type)
    attachment.save!
    attachment
  end

  it "writes image attachments into the chat workspace and describes them in the prompt" do
    payload = "png-bytes"
    stored = stored_attachment(name: "capture.png", mime_type: "image/png", bytes: payload)
    image_message = chat.messages.create!(
      role: "user",
      content: { text: "Inspect this image", attachments: [ { id: stored.id } ] }
    )
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, image_message.id)

    expect(received[:image_paths].size).to eq(1)
    image_path = Pathname(received[:image_paths].first)
    expect(image_path.dirname).to eq(workspace_path.join("attachments"))
    expect(image_path.extname).to eq(".png")
    expect(File.binread(image_path)).to eq(payload)
    expect(received[:prompt]).to include("Attached file: capture.png")
    expect(received[:prompt]).to include("saved at #{image_path}")
    expect(received[:prompt]).not_to include("saved at attachments/#{image_path.basename}")
    expect(received[:prompt]).to include("Use your normal file-reading tools to inspect it")
    expect(received[:file_paths]).to eq([])
  end

  it "adds a prompt note for PDF attachments when Claude does not support --file" do
    allow(described_class).to receive(:claude_file_flag_supported?).and_return(false)
    stored = stored_attachment(name: "brief.pdf", mime_type: "application/pdf", bytes: "%PDF")
    pdf_message = chat.messages.create!(
      role: "user",
      content: { text: "Read this", attachments: [ { id: stored.id } ] }
    )
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, pdf_message.id)

    expect(received[:image_paths]).to eq([])
    expect(received[:file_paths]).to eq([])
    pdf_path = Pathname(Dir[workspace_path.join("attachments", "*.pdf").to_s].sole)
    expect(pdf_path.basename.to_s).to end_with("-brief.pdf")
    expect(received[:prompt]).to include("[Attached file: brief.pdf saved at #{pdf_path}.")
    expect(received[:prompt]).to include("Read this")
    expect(Dir[workspace_path.join("attachments", "*.pdf").to_s].size).to eq(1)
  end

  it "materializes generic files with recognizable safe names and prompt paths" do
    stored = stored_attachment(name: "../../handler.rb", mime_type: "text/plain", bytes: "puts :ok\n")
    source_message = chat.messages.create!(
      role: "user",
      content: { text: "Review this source", attachments: [ { id: stored.id } ] }
    )
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) { received.merge!(kwargs); result_fixture(session_id: "chat-session-1", transcript_jsonl: "x") }

    described_class.perform_now(chat.id, source_message.id)

    source_path = Pathname(Dir[workspace_path.join("attachments", "*-handler.rb").to_s].sole)
    expect(File.read(source_path)).to eq("puts :ok\n")
    expect(received[:prompt]).to include("Attached file: handler.rb saved at #{source_path}")
    expect(received[:image_paths]).to be_empty
    expect(received[:file_paths]).to be_empty
  end

  it "can run a top-level chat before any repository is attached" do
    chat = ChatSession.create!(user: user)
    message = chat.messages.create!(role: "user", content: { text: "Inspect tkadauke/syrus" })
    top_level_path = workspace_root.join("top-level")
    allow(ChatWorkspace).to receive(:path_for).with(chat).and_return(top_level_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(chat).and_return(top_level_path)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, message.id)

    expect(received[:workspace_path]).to eq(top_level_path.to_s)
    expect(received[:prompt]).to include("Use `attach_repository(slug)`")
  end

  it "clears the stored next-step suggestion when a turn starts" do
    chat = ChatSession.create!(user: user, suggested_next_step: "Create an Epic from these findings")
    message = chat.messages.create!(role: "assistant", content: { text: "Proposal outcome" })
    top_level_path = workspace_root.join("suggestion")
    allow(ChatWorkspace).to receive(:path_for).with(chat).and_return(top_level_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(chat).and_return(top_level_path)

    suggestion_at_agent_start = :unset
    ChatTurnJob.agent_runner = ->(**_kwargs) {
      suggestion_at_agent_start = chat.reload.suggested_next_step
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, message.id)

    expect(suggestion_at_agent_start).to be_nil
    expect(chat.reload.suggested_next_step).to be_nil
  end

  it "passes a temporary git askpass helper to Claude for attached repositories and deletes it after success" do
    original_host = ENV["SYRUS_APP_HOST"]
    original_assume_ssl = ENV["SYRUS_ASSUME_SSL"]
    ENV["SYRUS_APP_HOST"] = "syrus.example.com"
    ENV["SYRUS_ASSUME_SSL"] = "true"
    allow(GithubClient).to receive(:for)
      .with(repository: repository, user: user)
      .and_return(instance_double(GithubClient, access_token: "ghp-chat-token"))
    askpass_path = nil

    ChatTurnJob.agent_runner = ->(env:, **_) {
      askpass_path = env.fetch("GIT_ASKPASS")
      expect(env.fetch("GIT_TERMINAL_PROMPT")).to eq("0")
      expect(env.fetch("SYRUS_CLI_URL")).to eq("https://syrus.example.com")
      resolved = McpInvocationContext.resolve_for_app_api(env.fetch("SYRUS_CLI_INVOCATION_CONTEXT"))
      expect(resolved.tool_context.chat_session).to eq(chat)
      expect(File.exist?(askpass_path)).to eq(true)
      expect(File.dirname(askpass_path)).to eq(Dir.tmpdir)
      expect(format("%o", File.stat(askpass_path).mode & 0o777)).to eq("700")
      expect(File.read(askpass_path)).to eq("#!/bin/sh\necho \"x-access-token:ghp-chat-token\"\n")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(askpass_path).to be_present
    expect(File.exist?(askpass_path)).to eq(false)
  ensure
    ENV["SYRUS_APP_HOST"] = original_host
    ENV["SYRUS_ASSUME_SSL"] = original_assume_ssl
  end

  it "deletes the temporary git askpass helper when Claude raises" do
    allow(GithubClient).to receive(:for)
      .with(repository: repository, user: user)
      .and_return(instance_double(GithubClient, access_token: "ghp-chat-token"))
    askpass_path = nil

    ChatTurnJob.agent_runner = ->(env:, **_) {
      askpass_path = env.fetch("GIT_ASKPASS")
      expect(File.exist?(askpass_path)).to eq(true)
      raise "agent failed"
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(askpass_path).to be_present
    expect(File.exist?(askpass_path)).to eq(false)
  end

  it "does not pass git askpass to Claude when no repository is attached" do
    top_level_chat = ChatSession.create!(user: user)
    message = top_level_chat.messages.create!(role: "user", content: { text: "Inspect tkadauke/syrus" })
    top_level_path = workspace_root.join("top-level-no-askpass")
    allow(ChatWorkspace).to receive(:path_for).with(top_level_chat).and_return(top_level_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(top_level_chat).and_return(top_level_path)

    expect(GithubClient).not_to receive(:for)
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(top_level_chat.id, message.id)

    expect(received[:env].fetch("GIT_TERMINAL_PROMPT")).to eq("0")
    expect(received[:env]).not_to have_key("GIT_ASKPASS")
    expect(received[:env]).to have_key("SYRUS_CLI_INVOCATION_CONTEXT")
  end

  it "refreshes already-cloned attached repository checkouts at turn start" do
    attached_repository = Factories.repository(user: user, owner: "acme", name: "toolbox", default_branch: "main")
    unmaterialized_repository = Factories.repository(user: user, owner: "acme", name: "not-cloned", default_branch: "main")
    chat.chat_attachments.create!(attachable: attached_repository)
    chat.chat_attachments.create!(attachable: unmaterialized_repository)
    FileUtils.mkdir_p(ChatWorkspace.repo_path_for(chat, repository).join(".git"))
    FileUtils.mkdir_p(ChatWorkspace.repo_path_for(chat, attached_repository).join(".git"))

    refreshed = []
    allow(ChatWorkspace).to receive(:attach_repository!) { |_chat, repo| refreshed << repo }
    ChatTurnJob.agent_runner = ->(**_) {
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(refreshed).to contain_exactly(repository, attached_repository)
  end

  it "logs and continues when an attached repository checkout refresh fails" do
    FileUtils.mkdir_p(ChatWorkspace.repo_path_for(chat, repository).join(".git"))
    allow(ChatWorkspace).to receive(:attach_repository!).with(chat, repository).and_raise(StandardError, "network unavailable")
    allow(Rails.logger).to receive(:warn)
    ran_agent = false
    ChatTurnJob.agent_runner = ->(**_) {
      ran_agent = true
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    expect {
      described_class.perform_now(chat.id, user_message.id)
    }.not_to raise_error

    expect(ran_agent).to eq(true)
    expect(Rails.logger).to have_received(:warn).with(
      /checkout refresh failed for chat ##{chat.id} #{repository.slug}: StandardError: network unavailable/
    )
  end

  it "preserves existing usage totals when invocation result usage fields are nil" do
    chat.update!(
      cumulative_input_tokens: 10,
      cumulative_output_tokens: 20,
      cumulative_cost_usd: 0.03
    )
    ChatTurnJob.agent_runner = ->(**_) {
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(chat.reload.cumulative_input_tokens).to eq(10)
    expect(chat.cumulative_output_tokens).to eq(20)
    expect(chat.cumulative_cost).to eq(BigDecimal("0.03"))
  end

  it "broadcasts chat controls after the agent turn finishes" do
    message = user_message
    ChatTurnJob.agent_runner = ->(**_) {
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    allow(AppEvents).to receive(:broadcast)
    expect(AppEvents).to receive(:broadcast).with(
      user: chat.user,
      type: "updated",
      resource: "chat",
      id: chat.id,
      changed: [ "controls" ],
      payload: include(
        action: "update_controls",
        agent_busy: false,
        stop_requested_at: nil
      )
    )

    described_class.perform_now(chat.id, message.id)
  end

  it "recalculates turn_in_flight from DB before broadcasting controls so broadcast reflects authoritative state" do
    message = user_message
    ChatTurnJob.agent_runner = ->(**_) {
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    expect_any_instance_of(ChatSession).to receive(:recalculate_turn_state!).and_call_original

    described_class.perform_now(chat.id, message.id)
  end

  it "clears stop requests and broadcasts controls when the turn fails before the agent starts" do
    message = user_message
    allow(ChatWorkspace).to receive(:ensure_root!).with(chat) do
      chat.update!(stop_requested_at: Time.current)
      raise "workspace unavailable"
    end

    expect(AppEvents).to receive(:broadcast).with(
      user: chat.user,
      type: "updated",
      resource: "chat",
      id: chat.id,
      changed: [ "controls" ],
      payload: include(
        action: "update_controls",
        stop_requested_at: nil
      )
    )

    described_class.perform_now(chat.id, message.id)

    expect(chat.reload.stop_requested_at).to be_nil
  end

  it "clears mid-turn stop requests and broadcasts controls when the agent errors" do
    message = user_message
    queued_message = chat.chat_queued_messages.create!(content: { "text" => "Continue after failure" })
    ChatTurnJob.agent_runner = ->(**_) {
      chat.update!(stop_requested_at: Time.current)
      raise "agent failed"
    }

    allow(AppEvents).to receive(:broadcast)
    expect(AppEvents).to receive(:broadcast).with(
      user: chat.user,
      type: "updated",
      resource: "chat",
      id: chat.id,
      changed: [ "controls" ],
      payload: include(
        action: "update_controls",
        stop_requested_at: nil
      )
    )

    expect {
      described_class.perform_now(chat.id, message.id)
    }.to have_enqueued_job(described_class).with(chat.id, kind_of(Integer))

    expect(chat.reload.stop_requested_at).to be_nil
    expect(queued_message.reload.delivered_at).to be_present
    expect(chat.messages.order(:created_at).pluck(:role, :content)).to include(
      [ "system", { "text" => "Cancelled by operator." } ],
      [ "user", { "text" => "Continue after failure" } ]
    )
  end

  it "promotes the next queued message after the agent turn finishes" do
    queued_message = chat.chat_queued_messages.create!(content: { "text" => "Follow up on aqueducts" })
    ChatTurnJob.agent_runner = ->(**_) {
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    expect {
      described_class.perform_now(chat.id, user_message.id)
    }.to have_enqueued_job(described_class).with(chat.id, kind_of(Integer))

    delivered = chat.messages.order(:created_at, :id).last
    expect(delivered).to have_attributes(role: "user", content: { "text" => "Follow up on aqueducts" })
    expect(queued_message.reload.delivered_at).to be_present
    expect(chat.reload.queued_messages).to be_empty
  end

  it "promotes a question answer received during the active turn" do
    question = chat.agent_questions.create!(
      questions: [ { "question" => "Which layout?", "options" => nil, "multiple" => false } ],
      asked_at: Time.current
    )
    ChatTurnJob.agent_runner = ->(**_) {
      expect {
        expect(question.answer_and_record!([ "Compact" ], sender_user: user)).to eq(true)
      }.not_to have_enqueued_job(described_class)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    expect {
      described_class.perform_now(chat.id, user_message.id)
    }.to have_enqueued_job(described_class).with(chat.id, kind_of(Integer)).once

    delivered = chat.messages.order(:created_at, :id).last
    expect(delivered).to have_attributes(role: "user", sender_user: user)
    expect(delivered.content).to include(
      "text" => "Q1: Which layout?\nA1: Compact",
      "source" => "agent_question_answer",
      "agent_question_id" => question.id
    )
    expect(chat.reload.queued_messages).to be_empty
  end

  it "promotes the next queued message after a provider failure finalizes the turn" do
    queued_message = chat.chat_queued_messages.create!(content: { "text" => "Recover from the failure" })
    ChatTurnJob.agent_runner = ->(**_) { raise "provider unavailable" }

    expect {
      described_class.perform_now(chat.id, user_message.id)
    }.to have_enqueued_job(described_class).with(chat.id, kind_of(Integer))

    expect(chat.reload.stop_requested_at).to be_nil
    expect(queued_message.reload.delivered_at).to be_present
    expect(chat.messages.order(:created_at, :id).pluck(:role, :content)).to include(
      [ "system", a_hash_including("text" => "Agent turn failed: RuntimeError: provider unavailable") ],
      [ "user", { "text" => "Recover from the failure" } ]
    )
  end

  it "cancels without starting the agent when stop was requested before process start" do
    message = user_message
    queued_message = chat.chat_queued_messages.create!(content: { "text" => "Promote after cancellation" })
    chat.update!(stop_requested_at: Time.current)
    called = false
    ChatTurnJob.agent_runner = ->(**_) {
      called = true
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    expect {
      described_class.perform_now(chat.id, message.id)
    }.to have_enqueued_job(described_class).with(chat.id, kind_of(Integer))

    expect(called).to eq(false)
    expect(chat.messages.order(:created_at).pluck(:role, :content)).to include(
      [ "system", { "text" => "Cancelled by operator." } ],
      [ "user", { "text" => "Promote after cancellation" } ]
    )
    expect(queued_message.reload.delivered_at).to be_present
    expect(chat.reload.queued_messages).to be_empty
    expect(chat.stop_requested_at).to be_nil
  end

  it "promotes a queued follow-up after cancellation once the process is terminal" do
    queued_message = chat.chat_queued_messages.create!(content: { "text" => "Continue after stop" })
    ChatTurnJob.agent_runner = ->(workspace_path:, process_started:, stop_requested:, **_) {
      process = SpawnedProcess.create!(
        kind: "agent",
        command: "claude --print",
        workdir: workspace_path,
        hostname: "worker-1",
        pid: 12345,
        started_at: Time.current
      )
      process_started.call(process)
      chat.update!(stop_requested_at: Time.current)

      expect(stop_requested.call).to eq(true)
      process.update!(finished_at: Time.current, outcome: "stopped")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    expect {
      described_class.perform_now(chat.id, user_message.id)
    }.to have_enqueued_job(described_class).with(chat.id, kind_of(Integer))

    expect(chat.messages.order(:created_at).pluck(:role, :content)).to include(
      [ "system", { "text" => "Cancelled by operator." } ],
      [ "user", { "text" => "Continue after stop" } ]
    )
    expect(queued_message.reload.delivered_at).to be_present
    expect(chat.reload.queued_messages).to be_empty
    expect(chat.stop_requested_at).to be_nil
  end

  it "closes a dangling tool call when cancellation interrupts the turn" do
    ChatTurnJob.agent_runner = ->(log_sink:, stop_requested:, **_) {
      log_sink.call(
        "● admin_overview",
        kind: "tool_call",
        tool_name: "syrus-chat-sidecar.admin_overview",
        tool_input: {},
        tool_use_id: "call_admin_overview"
      )
      chat.update!(stop_requested_at: Time.current)

      expect(stop_requested.call).to eq(true)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    tool_result = chat.messages.find_by!(role: "tool_result", tool_use_id: "call_admin_overview")
    expect(tool_result.tool_name).to eq("syrus-chat-sidecar.admin_overview")
    expect(tool_result.content).to include(
      "type" => "tool_result",
      "tool_use_id" => "call_admin_overview",
      "is_error" => true
    )
    expect(tool_result.content.dig("content", 0, "text")).to eq("Cancelled by operator before this tool returned.")
    expect(chat.messages.order(:created_at, :id).pluck(:role, :content)).to include(
      [ "system", { "text" => "Cancelled by operator." } ]
    )
  end

  it "marks a no-result provider exit as failed and closes dangling tool calls" do
    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call(
        "● Bash(sleep 10)",
        kind: "tool_call",
        tool_name: "Bash",
        tool_input: { "command" => "sleep 10" },
        tool_use_id: "call_sleep"
      )

      result_fixture(
        session_id: nil,
        transcript_jsonl: "x",
        exit_status: nil,
        is_error: true,
        outcome: "unknown_process_failure",
        final_text: "Claude process ended without a result event: the process exited without a status.",
        process_outcome: "unknown_process_failure",
        spawned_process_id: 123,
        silent_timed_out: false,
        stopped: false,
        operator_killed: false,
        aliveness_failed: false
      )
    }

    described_class.perform_now(chat.id, user_message.id)

    failure = chat.messages.where(role: "system").order(:created_at, :id).last
    expect(failure.content["text"]).to eq("Agent turn failed: Claude process ended without a result event: the process exited without a status.")
    expect(failure.content.dig("provider_error", "process")).to include(
      "outcome" => "unknown_process_failure",
      "spawned_process_id" => 123,
      "timed_out" => false,
      "silent_timed_out" => false,
      "stopped" => false,
      "operator_killed" => false,
      "aliveness_failed" => false
    )

    tool_result = chat.messages.find_by!(role: "tool_result", tool_use_id: "call_sleep")
    expect(tool_result.content.dig("content", 0, "text")).to eq("Agent turn failed before this tool returned.")
    expect(chat.reload).not_to be_turn_in_flight
  end

  it "treats a nonzero provider process exit as a failed chat turn" do
    ChatTurnJob.agent_runner = ->(**_) {
      result_fixture(
        session_id: nil,
        transcript_jsonl: "x",
        exit_status: 1,
        is_error: false,
        outcome: "process_failed",
        final_text: "Claude process ended without a result event: the process exited with status 1.",
        process_outcome: "process_failed",
        spawned_process_id: 456
      )
    }

    described_class.perform_now(chat.id, user_message.id)

    failure = chat.messages.where(role: "system").order(:created_at, :id).last
    expect(failure.content["text"]).to eq("Agent turn failed: Claude process ended without a result event: the process exited with status 1.")
    expect(failure.content.dig("provider_error", "process")).to include(
      "outcome" => "process_failed",
      "spawned_process_id" => 456,
      "exit_status" => 1
    )
    expect(chat.reload).not_to be_turn_in_flight
  end

  it "ends an interactive turn cleanly when authorization is checkpointed" do
    ChatTurnJob.agent_runner = ->(**_) {
      request = ChatPendingAction.create!(
        request_kind: "authorization_request", user: user, origin: chat, subject: user,
        runtime_role: "interactive_chat", deduplication_key: "chat-turn-authorization",
        purpose: "Request a protected operation"
      )
      request.checkpoint_authorization!(payload: { message_id: user_message.id })
      result_fixture(
        session_id: "authorization-session", exit_status: nil, is_error: false,
        outcome: "stopped", stopped: true
      )
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(chat.reload).not_to be_turn_in_flight
    expect(chat).to be_waiting_for_permission
    expect(chat.messages.where(role: "system").filter_map { |message| message.content["provider_error"] }).to be_empty
    expect(chat.provider_session_metadata.session_id).to eq("authorization-session")
  end

  it "does not promote a queued follow-up while the agent process is still live" do
    queued_message = chat.chat_queued_messages.create!(content: { "text" => "Wait for process exit" })
    ChatTurnJob.agent_runner = ->(workspace_path:, process_started:, stop_requested:, **_) {
      process = SpawnedProcess.create!(
        kind: "agent",
        command: "claude --print",
        workdir: workspace_path,
        hostname: "worker-1",
        started_at: Time.current,
        pid: 1234
      )
      process_started.call(process)
      chat.update!(stop_requested_at: Time.current)

      expect(stop_requested.call).to eq(true)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    expect {
      described_class.perform_now(chat.id, user_message.id)
    }.not_to have_enqueued_job(described_class)

    expect(queued_message.reload.delivered_at).to be_nil
    expect(chat.reload.queued_messages).to contain_exactly(queued_message)
    expect(chat).to be_agent_busy
  end

  it "delivers one queued message under repeated promotion attempts" do
    chat.messages.create!(role: "assistant", content: { "text" => "Done" })
    first = chat.chat_queued_messages.create!(content: { "text" => "First queued" })
    second = chat.chat_queued_messages.create!(content: { "text" => "Second queued" })

    expect {
      2.times { ChatQueuedMessagePromoter.deliver_one_if_idle!(chat) }
    }.to have_enqueued_job(described_class).once

    expect(first.reload.delivered_at).to be_present
    expect(second.reload.delivered_at).to be_nil
    user_texts = chat.messages.where(role: "user").map { |message| message.content["text"] }
    expect(user_texts.count("First queued")).to eq(1)
    expect(user_texts.count("Second queued")).to eq(0)
  end

  it "broadcasts chat controls before Codex pre-spawn work and when the agent process starts" do
    codex_user = Factories.user(codex_api_key: "sk-test", github_token: "ghp-test", chat_provider: "codex")
    codex_repository = Factories.repository(user: codex_user, owner: "acme", name: "broadcast-widgets", default_branch: "main")
    codex_chat = ChatSession.create!(repository: codex_repository, user: codex_user)
    message = codex_chat.messages.create!(role: "user", content: { text: "Use Codex" })
    codex_workspace_path = workspace_root.join("codex-broadcast-chat")
    allow(ChatWorkspace).to receive(:path_for).with(codex_chat).and_return(codex_workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(codex_chat).and_return(codex_workspace_path)
    events = []
    allow(AppEvents).to receive(:broadcast) { |**kwargs| events << kwargs }
    ChatTurnJob.agent_runner = ->(workspace_path:, process_started:, log_sink:, **_) {
      process = SpawnedProcess.create!(
        kind: "agent",
        command: "claude --print",
        workdir: workspace_path,
        hostname: "worker-1",
        pid: 12345,
        started_at: Time.current
      )
      process_started.call(process)
      process.update!(finished_at: Time.current, outcome: "succeeded")
      log_sink.call("Codex is ready.", kind: "assistant_text")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(codex_chat.id, message.id)

    control_events = events.select { |event| event[:changed] == [ "controls" ] }
    expect(control_events.map { |event| event.dig(:payload, :turn_in_flight) || event.dig(:payload, :agent_busy) }).to eq([ true, true, false ])
    expect(control_events.first.dig(:payload, :agent_busy)).to eq(false)
  end

  it "resumes the existing Claude session with a fresh snapshot and without the full system prompt" do
    chat.create_provider_session!(
      provider: "claude",
      session_id: "chat-session-1",
      transcript_jsonl: "old"
    )
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "chat-session-2", transcript_jsonl: "new")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:resume_session_id]).to eq("chat-session-1")
    expect(received[:prompt]).to include("Agent environment snapshot:")
    expect(received[:prompt]).to include("Chat: ##{chat.id} scoped to acme/widgets")
    expect(received[:prompt]).to include("What is the plan?")
    expect(received[:prompt]).not_to include("You are Syrus Chat")
    expect(chat.reload.provider_session).to have_attributes(
      session_id: "chat-session-2",
      transcript_jsonl: "new"
    )
  end

  it "does not load the full provider session transcript just to resume a chat" do
    chat.create_provider_session!(
      provider: "claude",
      session_id: "chat-session-1",
      transcript_jsonl: "old transcript " * 1_000
    )
    ChatTurnJob.agent_runner = ->(**_) {
      result_fixture(session_id: "chat-session-2", transcript_jsonl: "new")
    }
    selects = []
    callback = lambda do |_name, _started, _finished, _unique_id, payload|
      sql = payload[:sql].to_s
      selects << sql if sql.match?(/\ASELECT .*provider_sessions/i)
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.perform_now(chat.id, user_message.id)
    end

    expect(selects).not_to include(match(/SELECT\s+["`]provider_sessions["`]\.\*/i))
    expect(selects).to include(match(/SELECT\s+["`]provider_sessions["`]\.["`]id["`]/i))
  end

  it "includes compact persisted chat history when resuming a Claude session" do
    chat.messages.create!(role: "user", content: { text: "Earlier: focus on billing exports." })
    chat.messages.create!(role: "assistant", content: { text: "I found the CSV exporter and suggested adding filters." })
    chat.messages.create!(
      role: "system",
      content: {
        text: %(Proposal "Billing export" was confirmed as JOB-123 (proposal slug: billing-export).),
        source: "proposal_notification"
      }
    )
    chat.create_provider_session!(provider: "claude", session_id: "chat-session-1", transcript_jsonl: "old")

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "chat-session-2", transcript_jsonl: "new")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:resume_session_id]).to eq("chat-session-1")
    expect(received[:prompt]).to include("Recent persisted chat context fallback:")
    expect(received[:prompt]).to include("user: Earlier: focus on billing exports.")
    expect(received[:prompt]).to include("assistant: I found the CSV exporter")
    expect(received[:prompt]).to include("system: Proposal \"Billing export\" was confirmed as JOB-123")
    expect(received[:prompt]).to include("What is the plan?")
    expect(received[:prompt]).not_to include("You are Syrus Chat")
  end

  it "includes compact persisted chat history when a fresh Claude turn has no provider session" do
    chat.messages.create!(role: "user", content: { text: "Earlier: investigate chat 274." })
    chat.messages.create!(role: "assistant", content: { text: "I read the workflow plan and spawned review agents." })

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "new")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:resume_session_id]).to be_nil
    expect(received[:prompt]).to include("You are Syrus Chat")
    expect(received[:prompt]).to include("Recent persisted chat context fallback:")
    expect(received[:prompt]).to include("user: Earlier: investigate chat 274.")
    expect(received[:prompt]).to include("assistant: I read the workflow plan and spawned review agents.")
    expect(received[:prompt]).to include("What is the plan?")
  end

  it "summarizes tool calls and caps large tool results in resumed chat history" do
    huge_tool_result = "A" * 2_000
    chat.messages.create!(role: "user", content: { text: "Please inspect app/jobs/chat_turn_job.rb." })
    chat.messages.create!(
      role: "tool_use",
      tool_name: "Read",
      content: { input: { "file_path" => "app/jobs/chat_turn_job.rb", "irrelevant" => "x" * 1_500 } }
    )
    chat.messages.create!(
      role: "tool_result",
      tool_name: "Read",
      content: { result: [ { type: "text", text: huge_tool_result } ], is_error: false }
    )
    chat.create_provider_session!(provider: "claude", session_id: "chat-session-1", transcript_jsonl: "old")

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "chat-session-2", transcript_jsonl: "new")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:prompt]).to include("tool_use: Read")
    expect(received[:prompt]).to include("app/jobs/chat_turn_job.rb")
    expect(received[:prompt]).to include("tool_result: Read ok:")
    expect(received[:prompt]).to include("...[truncated]")
    expect(received[:prompt]).not_to include("A" * 1_200)
    expect(received[:prompt]).not_to include("irrelevant")
  end

  describe "ambiguous proposal batch dispatch" do
    include ActiveJob::TestHelper

    it "allows a retry before a reply is saved and keeps identical acknowledgments for separate clicks" do
      rows = [ { "proposal_id" => 1, "job_id" => 11 } ]
      ChatProposalOutcomeNotification.deliver_batch!(chat, 1, rows)
      first = chat.messages.sole
      ChatTurnJob.agent_runner = ->(**_) { result_fixture(exit_status: 1, is_error: true, outcome: "error") }
      perform_enqueued_jobs(only: ChatTurnJob)
      expect(chat.messages.where(role: "assistant")).to be_empty

      acknowledgment = first.content.fetch("acknowledgment")
      ChatTurnJob.agent_runner = ->(**kwargs) {
        kwargs.fetch(:log_sink).call(acknowledgment, kind: "assistant_text")
        result_fixture(session_id: "chat-session-1", transcript_jsonl: "{\"type\":\"system\"}\n")
      }
      ChatTurnJob.perform_now(chat.id, first.id)
      ChatProposalOutcomeNotification.deliver_batch!(chat, 2, [ { "proposal_id" => 2, "job_id" => 12 } ])
      second = chat.messages.order(:id).last
      perform_enqueued_jobs(only: ChatTurnJob)

      expect(chat.messages.where(role: "assistant").pluck(:chat_turn_message_id)).to contain_exactly(first.id, second.id)
    end

    it "acknowledges a notice once when the queue accepts a turn before reporting failure" do
      card = chat.proposals.create!(slug: "foundation", title: "Foundation", body: "Build it.", repository: repository)
      batch = chat.proposal_batches.create!(user: user, proposal_ids: [ card.id ], request_key: "replay",
        route_to_backlog: true, results: [])
      accepted = false
      allow(ChatTurnJob.queue_adapter).to receive(:enqueue).and_wrap_original do |enqueue, job|
        result = enqueue.call(job)
        if job.is_a?(ChatTurnJob) && !accepted
          accepted = true
          raise SolidQueue::Job::EnqueueError, "connection lost after commit"
        end
        result
      end

      ChatProposalBatchJob.perform_now(batch.id, locale: "en")
      expect(batch.reload.completed_at).to be_nil
      perform_enqueued_jobs(only: ChatProposalBatchJob)
      expect(batch.reload.completed_at).to be_present
      notice = chat.messages.where(role: "system").sole
      expect(ChatTurnJob).to have_been_enqueued.with(chat.id, notice.id).twice
      acknowledgment = notice.content.fetch("acknowledgment")
      prompts = []
      ChatTurnJob.agent_runner = ->(**kwargs) {
        prompts << kwargs.fetch(:prompt)
        kwargs.fetch(:log_sink).call(acknowledgment, kind: "assistant_text")
        result_fixture(session_id: "chat-session-1", transcript_jsonl: "{\"type\":\"system\"}\n")
      }

      perform_enqueued_jobs(only: ChatTurnJob)

      expect(prompts.sole).to include(acknowledgment)
      expect(chat.messages.where(role: "assistant").sole.content).to eq([ { "type" => "text", "text" => acknowledgment } ])
      expect(chat.reload).not_to be_turn_in_flight
    end
  end

  it "acknowledges a promoted bulk confirmation in one turn without listing individual cards" do
    chat.update!(turn_in_flight: true)
    rows = Array.new(24) { |i| { "proposal_id" => i + 1, "job_id" => i + 100, "proposal_slug" => "work-#{i}" } }
    ChatProposalOutcomeNotification.deliver_batch!(chat, 1, rows)
    chat.reload.update!(turn_in_flight: false)
    expect { ChatQueuedMessagePromoter.deliver_one_if_idle!(chat) }.to have_enqueued_job(ChatTurnJob).once
    message = chat.messages.sole
    acknowledgment = message.content.fetch("acknowledgment")
    prompts = []
    ChatTurnJob.agent_runner = ->(**kwargs) {
      prompts << kwargs.fetch(:prompt)
      kwargs.fetch(:log_sink).call(acknowledgment, kind: "assistant_text")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "{\"type\":\"system\"}\n")
    }

    described_class.perform_now(chat.id, message.id)

    expect(prompts.sole).to include("reply with exactly:\n#{acknowledgment}")
    expect(prompts.sole).not_to include("work-23")
    expect(chat.messages.where(role: "assistant").sole.content).to eq([ { "type" => "text", "text" => acknowledgment } ])
    expect(chat.queued_messages.reload).to be_empty
  end

  it "runs proposal outcome control turns with a terse acknowledgment prompt" do
    control_message = chat.messages.create!(
      role: "system",
      content: {
        "text" => "Proposal confirmed. JOB-716 \"Map auth\" was created.",
        "source" => "proposal_notification",
        "outcome" => "confirmed",
        "acknowledgment" => "Confirmed JOB-716."
      }
    )
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      kwargs[:log_sink].call("Confirmed JOB-716.", kind: "assistant_text")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "{\"type\":\"system\"}\n")
    }

    described_class.perform_now(chat.id, control_message.id)

    expect(received[:prompt]).to include("This is a Syrus control event, not an operator-authored chat message.")
    expect(received[:prompt]).to include("Default behavior: reply with exactly:\nConfirmed JOB-716.")
    expect(received[:prompt]).to include("Only do more if this outcome unlocks concrete follow-up automation")
    expect(received[:prompt]).to include("Do not restate your operating instructions")
    expect(received[:prompt]).not_to include("You are Syrus Chat")
    expect(chat.messages.order(:created_at).pluck(:role)).to eq([ "system", "assistant" ])
    expect(chat.messages.order(:created_at).last.content).to eq([ { "type" => "text", "text" => "Confirmed JOB-716." } ])
  end

  it "runs Codex chat turns with chat MCP servers and captures a Codex session" do
    codex_user = Factories.user(codex_api_key: "sk-test", github_token: "ghp-test", chat_provider: "codex")
    codex_repository = Factories.repository(user: codex_user, owner: "acme", name: "codex-widgets", default_branch: "main")
    codex_chat = ChatSession.create!(repository: codex_repository, user: codex_user)
    codex_message = codex_chat.messages.create!(role: "user", content: { text: "Use Codex for this" })
    codex_workspace_path = workspace_root.join("codex-chat")
    allow(ChatWorkspace).to receive(:path_for).with(codex_chat).and_return(codex_workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(codex_chat).and_return(codex_workspace_path)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      kwargs[:log_sink].call("Codex response", kind: "assistant_text")
      kwargs[:log_sink].call(
        "[codex mcp] syrus-chat-sidecar.repo_info started",
        kind: "tool_call",
        tool_name: "mcp__syrus-chat-sidecar__repo_info",
        tool_input: { "repository_id" => codex_repository.id, "status" => "started" },
        tool_use_id: "call_1"
      )
      kwargs[:log_sink].call(
        "[codex mcp] syrus-chat-sidecar.repo_info completed",
        kind: "tool_result",
        tool_name: "mcp__syrus-chat-sidecar__repo_info",
        tool_result_content: { "slug" => codex_repository.slug },
        tool_result_error: false,
        tool_use_id: "call_1"
      )
      kwargs[:log_sink].call(
        "[codex command] bin/rails test started",
        kind: "tool_call",
        tool_name: "Command",
        tool_input: { "command" => "bin/rails test", "status" => "started" },
        tool_use_id: "cmd_1"
      )
      result_fixture(session_id: "codex-thread-1", transcript_jsonl: "{\"type\":\"session_meta\"}\n")
    }

    described_class.perform_now(codex_chat.id, codex_message.id)

    expect(received).to include(
      workspace_path: codex_workspace_path.to_s,
      prompt: include("Use Codex for this"),
      api_key: "sk-test",
      codex_home: ChatWorkspace.agent_home_for(codex_chat, "codex").to_s,
      resume_session_id: nil
    )
    expect(received[:mcp_servers]).to include(
      "syrus-chat-sidecar" => include(
        command: Rails.root.join("bin/syrus-mcp-proxy").to_s,
        args: [],
        required: true
      ),
      "syrus-chat-deferred-sidecar" => include(
        command: Rails.root.join("bin/syrus-mcp-proxy").to_s,
        args: [],
        required: false
      )
    )
    expect(received.dig(:mcp_servers, "syrus-chat-sidecar", :env)).to include(
      "PATH" => ENV.fetch("PATH")
    )
    expect(received.dig(:mcp_servers, "syrus-chat-sidecar", :env, "SYRUS_MCP_PROXY_URL")).to match(%r{\Ahttp://127\.0\.0\.1:\d+/mcp\z})
    expect(received.dig(:mcp_servers, "syrus-chat-sidecar", :env, "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")).to be_present
    messages = codex_chat.messages.order(:created_at).to_a
    expect(messages.map(&:role)).to eq([ "user", "assistant", "tool_use", "tool_result", "tool_use", "tool_result" ])
    expect(messages.third).to have_attributes(
      tool_name: "mcp__syrus-chat-sidecar__repo_info",
      content: {
        "type" => "tool_use",
        "id" => "call_1",
        "name" => "mcp__syrus-chat-sidecar__repo_info",
        "input" => { "repository_id" => codex_repository.id, "status" => "started" }
      }
    )
    expect(messages.fourth).to have_attributes(
      tool_name: "mcp__syrus-chat-sidecar__repo_info",
      content: {
        "type" => "tool_result",
        "tool_use_id" => "call_1",
        "content" => { "slug" => codex_repository.slug },
        "is_error" => false
      }
    )
    expect(messages.fifth).to have_attributes(
      tool_name: "Command",
      content: {
        "type" => "tool_use",
        "id" => "cmd_1",
        "name" => "Command",
        "input" => { "command" => "bin/rails test", "status" => "started" }
      }
    )
    expect(messages[5]).to have_attributes(
      tool_name: "Command",
      content: {
        "type" => "tool_result",
        "tool_use_id" => "cmd_1",
        "content" => [ { "type" => "text", "text" => "Agent turn ended before this tool returned." } ],
        "is_error" => true,
        "cleanup_reason" => "turn_ended",
        "benign_cleanup" => true
      }
    )
    expect(codex_chat.reload.provider_session).to have_attributes(
      provider: "codex",
      session_id: "codex-thread-1",
      transcript_jsonl: "{\"type\":\"session_meta\"}\n"
    )
  end

  it "uses the chat-level provider override for a turn" do
    mixed_user = Factories.user(
      agent_provider: "claude",
      chat_provider: nil,
      claude_oauth_token: "oat-test",
      codex_api_key: "sk-test",
      github_token: "ghp-test"
    )
    mixed_repository = Factories.repository(user: mixed_user, owner: "acme", name: "provider-override", default_branch: "main")
    mixed_chat = ChatSession.create!(repository: mixed_repository, user: mixed_user, chat_provider: "codex")
    mixed_message = mixed_chat.messages.create!(role: "user", content: { text: "Use the chat override" })
    mixed_workspace_path = workspace_root.join("provider-override-chat")
    allow(ChatWorkspace).to receive(:path_for).with(mixed_chat).and_return(mixed_workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(mixed_chat).and_return(mixed_workspace_path)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "codex-thread-override", transcript_jsonl: "{\"type\":\"session_meta\"}\n")
    }

    described_class.perform_now(mixed_chat.id, mixed_message.id)

    expect(received).to include(
      api_key: "sk-test",
      codex_home: ChatWorkspace.agent_home_for(mixed_chat, "codex").to_s
    )
    expect(mixed_chat.reload.provider_session.provider).to eq("codex")
  end

  it "pins the user default chat provider when the chat provider is blank" do
    codex_user = Factories.user(
      agent_provider: "codex",
      chat_provider: nil,
      codex_api_key: "sk-test",
      github_token: "ghp-test"
    )
    codex_repository = Factories.repository(user: codex_user, owner: "acme", name: "default-provider", default_branch: "main")
    codex_chat = ChatSession.create!(repository: codex_repository, user: codex_user, chat_provider: nil)
    codex_message = codex_chat.messages.create!(role: "user", content: { text: "Use my default" })
    codex_workspace_path = workspace_root.join("default-provider-chat")
    allow(ChatWorkspace).to receive(:path_for).with(codex_chat).and_return(codex_workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(codex_chat).and_return(codex_workspace_path)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "codex-thread-default", transcript_jsonl: "{\"type\":\"session_meta\"}\n")
    }

    described_class.perform_now(codex_chat.id, codex_message.id)

    expect(received).to include(
      api_key: "sk-test",
      codex_home: ChatWorkspace.agent_home_for(codex_chat, "codex").to_s
    )
    expect(codex_chat.reload.chat_provider).to eq("codex")
    expect(codex_chat.reload.provider_session.provider).to eq("codex")
  end

  it "continues a blank-provider Claude chat with Claude after the user default changes to Codex" do
    stable_user = Factories.user(
      agent_provider: "claude",
      chat_provider: "claude",
      claude_oauth_token: "oat-test",
      codex_api_key: "sk-test",
      github_token: "ghp-test"
    )
    stable_repository = Factories.repository(user: stable_user, owner: "acme", name: "claude-stable", default_branch: "main")
    stable_chat = ChatSession.create!(repository: stable_repository, user: stable_user, chat_provider: nil)
    stable_chat.messages.create!(role: "user", content: { text: "Start on Claude" })
    stable_chat.pin_chat_provider!
    stable_user.update!(chat_provider: "codex")
    followup = stable_chat.messages.create!(role: "user", content: { text: "Continue after default changed" })
    stable_workspace_path = workspace_root.join("claude-stable-chat")
    allow(ChatWorkspace).to receive(:path_for).with(stable_chat).and_return(stable_workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(stable_chat).and_return(stable_workspace_path)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "claude-stable-session", transcript_jsonl: "x")
    }

    described_class.perform_now(stable_chat.id, followup.id)

    expect(received).to include(oauth_token: "oat-test")
    expect(received).not_to include(:api_key)
    expect(stable_chat.reload.chat_provider).to eq("claude")
    expect(stable_chat.provider_session.provider).to eq("claude")
  end

  it "continues a blank-provider Codex chat with Codex after the user default changes to Claude" do
    stable_user = Factories.user(
      agent_provider: "codex",
      chat_provider: "codex",
      claude_oauth_token: "oat-test",
      codex_api_key: "sk-test",
      github_token: "ghp-test"
    )
    stable_repository = Factories.repository(user: stable_user, owner: "acme", name: "codex-stable", default_branch: "main")
    stable_chat = ChatSession.create!(repository: stable_repository, user: stable_user, chat_provider: nil)
    stable_chat.messages.create!(role: "user", content: { text: "Start on Codex" })
    stable_chat.pin_chat_provider!
    stable_user.update!(chat_provider: "claude")
    followup = stable_chat.messages.create!(role: "user", content: { text: "Continue after default changed" })
    stable_workspace_path = workspace_root.join("codex-stable-chat")
    allow(ChatWorkspace).to receive(:path_for).with(stable_chat).and_return(stable_workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(stable_chat).and_return(stable_workspace_path)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "codex-stable-session", transcript_jsonl: "{\"type\":\"session_meta\"}\n")
    }

    described_class.perform_now(stable_chat.id, followup.id)

    expect(received).to include(
      api_key: "sk-test",
      codex_home: ChatWorkspace.agent_home_for(stable_chat, "codex").to_s
    )
    expect(received).not_to include(:oauth_token)
    expect(stable_chat.reload.chat_provider).to eq("codex")
    expect(stable_chat.provider_session.provider).to eq("codex")
  end

  it "includes compact persisted chat history when resuming a Codex session" do
    codex_user = Factories.user(codex_api_key: "sk-test", github_token: "ghp-test", chat_provider: "codex")
    codex_repository = Factories.repository(user: codex_user, owner: "acme", name: "codex-context", default_branch: "main")
    codex_chat = ChatSession.create!(repository: codex_repository, user: codex_user)
    codex_chat.messages.create!(role: "user", content: { text: "Earlier Codex request: inspect the queue filters." })
    codex_chat.messages.create!(role: "assistant", content: { text: "The queue filters are in Admin::Queue::Filter." })
    codex_chat.create_provider_session!(
      provider: "codex",
      session_id: "codex-thread-1",
      transcript_jsonl: "{\"type\":\"session_meta\"}\n"
    )
    codex_message = codex_chat.messages.create!(role: "user", content: { text: "Continue from there." })
    codex_workspace_path = workspace_root.join("codex-context-chat")
    allow(ChatWorkspace).to receive(:path_for).with(codex_chat).and_return(codex_workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(codex_chat).and_return(codex_workspace_path)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "codex-thread-2", transcript_jsonl: "{\"type\":\"turn\"}\n")
    }

    described_class.perform_now(codex_chat.id, codex_message.id)

    expect(received[:resume_session_id]).to eq("codex-thread-1")
    # The provider rehydrates from ChatMessage rows rather than replaying the
    # stored transcript, so what it hands over is the rehydrated stream. Note
    # that stream is NOT in Codex's on-disk rollout format, which is why
    # CodexInvocation refuses to write it over a rollout -- see
    # CodexRolloutSanitizer and the resume specs in the codex_agent plugin.
    expect(received[:resume_transcript_jsonl]).to include("thread.started")
    expect(received[:prompt]).to include("Recent persisted chat context fallback:")
    expect(received[:prompt]).to include("user: Earlier Codex request: inspect the queue filters.")
    expect(received[:prompt]).to include("assistant: The queue filters are in Admin::Queue::Filter.")
    expect(received[:prompt]).to include("Continue from there.")
    expect(received[:prompt]).not_to include("You are Syrus Chat")
  end

  it "rehydrates a Codex transcript from ChatMessages when the prior session was Claude" do
    codex_user = Factories.user(codex_api_key: "sk-test", github_token: "ghp-test", chat_provider: "codex")
    codex_repository = Factories.repository(user: codex_user, owner: "acme", name: "mixed-provider", default_branch: "main")
    codex_chat = ChatSession.create!(repository: codex_repository, user: codex_user)
    codex_chat.create_provider_session!(
      provider: "claude",
      session_id: "claude-session-1",
      transcript_jsonl: "old"
    )
    codex_chat.messages.create!(role: "assistant", content: [{ "type" => "text", "text" => "Here is what I found." }])
    codex_message = codex_chat.messages.create!(role: "user", content: { text: "Continue in Codex" })
    codex_workspace_path = workspace_root.join("mixed-provider-chat")
    allow(ChatWorkspace).to receive(:path_for).with(codex_chat).and_return(codex_workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(codex_chat).and_return(codex_workspace_path)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "codex-thread-1", transcript_jsonl: "new")
    }

    described_class.perform_now(codex_chat.id, codex_message.id)

    # Session_id is passed through regardless of provider so rehydration can use it as thread_id
    expect(received[:resume_session_id]).to eq("claude-session-1")
    # Rehydrated Codex JSONL from ChatMessage rows
    expect(received[:resume_transcript_jsonl]).to be_present
    rehydrated = received[:resume_transcript_jsonl].lines.map { |l| JSON.parse(l) }
    expect(rehydrated.first).to include("type" => "thread.started", "thread_id" => "claude-session-1")
    expect(rehydrated.last).to include("type" => "turn.completed")
    # Elaboration-guidance path instead of full system prompt (we have a session to resume)
    expect(received[:prompt]).not_to include("You are Syrus Chat")
    expect(codex_chat.reload.provider_session).to have_attributes(
      provider: "codex",
      session_id: "codex-thread-1",
      transcript_jsonl: "new"
    )
  end

  # The cached-transcript fast path was removed when Codex chat resume stopped
  # replaying raw rollouts (they could carry a prior turn's MCP invocation
  # token). Resume now always rehydrates from ChatMessage rows, which are the
  # record of the conversation.
  it "rehydrates from ChatMessage rows rather than replaying the cached transcript on same-provider resume" do
    codex_user = Factories.user(codex_api_key: "sk-test", github_token: "ghp-test", chat_provider: "codex")
    codex_repository = Factories.repository(user: codex_user, owner: "acme", name: "codex-resume", default_branch: "main")
    codex_chat = ChatSession.create!(repository: codex_repository, user: codex_user)
    codex_chat.create_provider_session!(
      provider: "codex",
      session_id: "codex-thread-1",
      transcript_jsonl: "{\"type\":\"thread.started\"}\n"
    )
    codex_message = codex_chat.messages.create!(role: "user", content: { text: "Next Codex turn" })
    codex_workspace_path = workspace_root.join("codex-resume-chat")
    allow(ChatWorkspace).to receive(:path_for).with(codex_chat).and_return(codex_workspace_path)
    allow(ChatWorkspace).to receive(:ensure_root!).with(codex_chat).and_return(codex_workspace_path)

    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "codex-thread-1", transcript_jsonl: "updated")
    }

    described_class.perform_now(codex_chat.id, codex_message.id)

    expect(received[:resume_session_id]).to eq("codex-thread-1")
    # Not the stored transcript verbatim: a freshly rehydrated stream carrying
    # this session's id, so no earlier turn's MCP context travels with it.
    expect(received[:resume_transcript_jsonl]).not_to eq("{\"type\":\"thread.started\"}\n")
    expect(received[:resume_transcript_jsonl]).to include("codex-thread-1")
  end

  it "writes a rehydrated Claude JSONL to disk when resuming after a Codex session" do
    Dir.mktmpdir("syrus-claude-home") do |home|
      saved_home = ENV["HOME"]
      ENV["HOME"] = home

      codex_chat = ChatSession.create!(repository: repository, user: user)
      codex_chat.create_provider_session!(provider: "codex", session_id: "codex-thread-1", transcript_jsonl: "codex-data")
      codex_chat.messages.create!(role: "assistant", content: [{ "type" => "text", "text" => "Codex was here." }])
      claude_message = codex_chat.messages.create!(role: "user", content: { text: "Now use Claude" })
      allow(ChatWorkspace).to receive(:path_for).with(codex_chat).and_return(workspace_path)
      allow(ChatWorkspace).to receive(:ensure_root!).with(codex_chat).and_return(workspace_path)

      written_before_run = nil
      ChatTurnJob.agent_runner = ->(**kwargs) {
        path = ProviderSession.canonical_path_for(home: home, cwd: workspace_path, session_id: "codex-thread-1")
        written_before_run = File.read(path) if File.exist?(path)
        result_fixture(session_id: "codex-thread-1", transcript_jsonl: "x")
      }

      described_class.perform_now(codex_chat.id, claude_message.id)

      # The rehydrated Claude JSONL must be on disk before the runner is called
      expect(written_before_run).to be_present
      rehydrated = written_before_run.lines.map { |l| JSON.parse(l) }
      expect(rehydrated.first).to include("type" => "system", "subtype" => "init", "session_id" => "codex-thread-1")
    ensure
      ENV["HOME"] = saved_home
    end
  end

  it "writes a rehydrated Claude JSONL to disk when the session file is missing for same-provider resume" do
    Dir.mktmpdir("syrus-claude-home") do |home|
      saved_home = ENV["HOME"]
      ENV["HOME"] = home

      chat.create_provider_session!(provider: "claude", session_id: "missing-session-1", transcript_jsonl: "old-cached")
      chat.messages.create!(role: "assistant", content: [{ "type" => "text", "text" => "Prior response." }])
      next_message = chat.messages.create!(role: "user", content: { text: "Resume please" })

      # No JSONL file on disk — simulate a missing disk file (worker restart, etc.)
      path = ProviderSession.canonical_path_for(home: home, cwd: workspace_path, session_id: "missing-session-1")
      expect(File.exist?(path)).to eq(false)

      written_before_run = nil
      ChatTurnJob.agent_runner = ->(**kwargs) {
        written_before_run = File.read(path) if File.exist?(path)
        result_fixture(session_id: "missing-session-1", transcript_jsonl: "x")
      }

      described_class.perform_now(chat.id, next_message.id)

      expect(written_before_run).to be_present
      rehydrated = written_before_run.lines.map { |l| JSON.parse(l) }
      expect(rehydrated.first).to include("type" => "system", "subtype" => "init", "session_id" => "missing-session-1")
    ensure
      ENV["HOME"] = saved_home
    end
  end

  it "does not persist nameless tool call events" do
    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("[codex mcp] started", kind: "tool_call", tool_input: { "status" => "started" })
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "{}\n")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(chat.messages.where(role: "tool_use")).to be_empty
  end

  it "records available and unavailable MCP tools while suppressing pending-only MCP health" do
    Dir.mktmpdir("syrus-mcp-sidecar-logs") do |dir|
      saved_data_root = ENV["SYRUS_DATA_ROOT"]
      ENV["SYRUS_DATA_ROOT"] = dir

      ChatTurnJob.agent_runner = ->(log_sink:, **_) {
        log_sink.call(
          "[mcp_servers] syrus-chat-sidecar=pending syrus-chat-deferred-sidecar=pending",
          kind: "system",
          mcp_servers: [
            { "name" => "syrus-chat-sidecar", "status" => "pending" },
            { "name" => "syrus-chat-deferred-sidecar", "status" => "pending" }
          ]
        )
        log_sink.call(
          "[mcp_servers] syrus-chat-sidecar=connected syrus-chat-deferred-sidecar=connected",
          kind: "system",
          mcp_servers: [
            { "name" => "syrus-chat-sidecar", "status" => "connected" },
            { "name" => "syrus-chat-deferred-sidecar", "status" => "connected" }
          ]
        )
        log_sink.call(
          "[mcp_servers] syrus-chat-sidecar=failed syrus-chat-deferred-sidecar=failed",
          kind: "system",
          mcp_servers: [
            { "name" => "syrus-chat-sidecar", "status" => "failed" },
            { "name" => "syrus-chat-deferred-sidecar", "status" => "failed" }
          ]
        )
        result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
      }

      described_class.perform_now(chat.id, user_message.id)

      mcp_messages = chat.messages.where(role: "system").order(:id).last(2)
      expect(mcp_messages.map { |message| message.content["text"] }).to eq([
        "[mcp_servers] syrus-chat-sidecar=connected syrus-chat-deferred-sidecar=connected",
        "[mcp_servers] syrus-chat-sidecar=failed syrus-chat-deferred-sidecar=failed"
      ])

      connected, failed = mcp_messages
      expect(connected.content.dig("mcp_health", 0)).to include(
        "name" => "syrus-chat-sidecar",
        "status" => "connected",
        "available_tools" => include("propose_job", "repo_info"),
        "pending_tools" => [],
        "unavailable_tools" => []
      )
      expect(connected.content.dig("mcp_health", 1)).to include(
        "name" => "syrus-chat-deferred-sidecar",
        "status" => "connected",
        "available_tools" => include("draw_shape", "read_workflow"),
        "pending_tools" => [],
        "unavailable_tools" => []
      )
      expect(failed.content.dig("mcp_health", 0)).to include(
        "status" => "failed",
        "available_tools" => [],
        "pending_tools" => [],
        "unavailable_tools" => include("propose_job", "repo_info")
      )
      expect(failed.content.dig("mcp_health", 1)).to include(
        "status" => "failed",
        "available_tools" => [],
        "pending_tools" => [],
        "unavailable_tools" => include("draw_shape", "read_workflow")
      )
    ensure
      ENV["SYRUS_DATA_ROOT"] = saved_data_root
    end
  end

  describe "McpStartupTiming phases" do
    def spawn_agent_process!(workspace_path, process_started)
      process = SpawnedProcess.create!(
        kind: "agent",
        command: "claude --print",
        workdir: workspace_path,
        hostname: "worker-1",
        pid: 4242,
        started_at: Time.current
      )
      process_started.call(process)
    end

    def recorded_phases
      McpStartupPhaseEvent.where(chat_session_id: chat.id, chat_message_id: user_message.id)
    end

    it "records the agent-observed MCP startup phases for a successful turn" do
      ChatTurnJob.agent_runner = ->(workspace_path:, process_started:, log_sink:, **_) {
        spawn_agent_process!(workspace_path, process_started)
        log_sink.call(
          "[mcp_servers] syrus-chat-sidecar=connected",
          kind: "system",
          mcp_servers: [ { "name" => "syrus-chat-sidecar", "status" => "connected" } ]
        )
        log_sink.call("All good.", kind: "assistant_text")
        result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
      }

      described_class.perform_now(chat.id, user_message.id)
      Observability::EventSink.flush!(kinds: [ :mcp_startup_phase ])

      expect(recorded_phases.pluck(:phase)).to contain_exactly(
        "agent_process_spawn", "required_server_ready", "first_assistant_message"
      )
      expect(recorded_phases.find_by(phase: "agent_process_spawn").provider).to eq("claude")
      expect(recorded_phases.find_by(phase: "required_server_ready").server_name).to eq("syrus-chat-sidecar")
      # Every phase only ever fires once, even though the agent reports the
      # server connected on every subsequent system line.
      log_sink_calls = recorded_phases.where(phase: "required_server_ready").count
      expect(log_sink_calls).to eq(1)
    end

    it "captures a slow MCP startup as a wide gap between phases instead of dropping the data" do
      # `travel` zeroes sub-second precision on its target time (avoids
      # off-by-one-second MySQL rounding surprises); start from an
      # already-zeroed instant so every phase in this example is recorded on
      # the same footing and the deltas below come out exact.
      travel_to Time.current.change(usec: 0)
      ChatTurnJob.agent_runner = ->(workspace_path:, process_started:, log_sink:, **_) {
        spawn_agent_process!(workspace_path, process_started)
        travel 45.seconds # the sidecar took its time handshaking
        log_sink.call(
          "[mcp_servers] syrus-chat-sidecar=connected",
          kind: "system",
          mcp_servers: [ { "name" => "syrus-chat-sidecar", "status" => "connected" } ]
        )
        travel 5.seconds # and the model took a while to say anything
        log_sink.call("Finally ready.", kind: "assistant_text")
        result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
      }

      described_class.perform_now(chat.id, user_message.id)
      Observability::EventSink.flush!(kinds: [ :mcp_startup_phase ])

      spawn_at = recorded_phases.find_by(phase: "agent_process_spawn").occurred_at
      ready_at = recorded_phases.find_by(phase: "required_server_ready").occurred_at
      first_message_at = recorded_phases.find_by(phase: "first_assistant_message").occurred_at

      expect(ready_at - spawn_at).to be >= 45.seconds
      expect(first_message_at - ready_at).to be >= 5.seconds
    end

    it "attributes a handshake timeout to the first startup phase the turn never reached" do
      ChatTurnJob.agent_runner = ->(workspace_path:, process_started:, log_sink:, **_) {
        spawn_agent_process!(workspace_path, process_started)
        # The sidecar never reports a connected/failed status and the model
        # never replies -- e.g. the MCP handshake wedged. No further
        # log_sink calls, matching a real hung sidecar subprocess.
        result_fixture(session_id: "chat-session-1", is_error: true, outcome: "mcp_sidecar_failed", final_text: nil)
      }

      expect(McpStartupTiming).to receive(:log_stalled_phase!)
        .with(chat_session_id: chat.id, chat_message_id: user_message.id)
        .and_call_original

      described_class.perform_now(chat.id, user_message.id)

      expect(recorded_phases.pluck(:phase)).to eq([ "agent_process_spawn" ])
      # "sidecar_process_spawn" is the next phase in canonical order and was
      # never recorded -- the sidecar subprocess never even reported existing.
      expect(McpStartupTiming.stalled_phase_for(chat_session_id: chat.id, chat_message_id: user_message.id))
        .to eq("sidecar_process_spawn")
    end

    it "also attributes a plain process timeout (not just an explicit mcp_sidecar_failed outcome)" do
      ChatTurnJob.agent_runner = ->(workspace_path:, process_started:, log_sink:, **_) {
        spawn_agent_process!(workspace_path, process_started)
        result_fixture(session_id: "chat-session-1", timed_out: true, is_error: false, outcome: nil, final_text: nil)
      }

      expect(McpStartupTiming).to receive(:log_stalled_phase!).and_call_original

      described_class.perform_now(chat.id, user_message.id)
    end
  end

  it "attaches failed MCP sidecar stderr to unavailable MCP health messages" do
    Dir.mktmpdir("syrus-mcp-sidecar-logs") do |dir|
      saved_data_root = ENV["SYRUS_DATA_ROOT"]
      ENV["SYRUS_DATA_ROOT"] = dir
      path = McpSidecarLog.chat_path_for(
        chat.id,
        message_id: user_message.id,
        server_name: "syrus-chat-sidecar"
      )
      path.dirname.mkpath
      path.write("boot failed\nstack line\n")

      ChatTurnJob.agent_runner = ->(log_sink:, **_) {
        log_sink.call(
          "[mcp_servers] syrus-chat-sidecar=failed",
          kind: "system",
          mcp_servers: [
            { "name" => "syrus-chat-sidecar", "status" => "failed" }
          ]
        )
        result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
      }

      described_class.perform_now(chat.id, user_message.id)

      message = chat.messages.where(role: "system").order(:id).last
      expect(message.content["text"]).to include("[mcp_sidecar_stderr]")
      expect(message.content["mcp_sidecar_stderr"]).to include(
        "syrus-chat-sidecar:\nboot failed\nstack line\n"
      )
    ensure
      ENV["SYRUS_DATA_ROOT"] = saved_data_root
    end
  end

  it "maps MCP server names to advertised chat tool names" do
    job = described_class.new
    job.instance_variable_set(:@chat, chat)

    expect(job.send(:mcp_tool_names_for, "syrus-chat-sidecar")).to include("propose_job", "repo_info", "rename_chat", "pin_chat", "unpin_chat")
    expect(job.send(:mcp_tool_names_for, "syrus-chat-sidecar")).not_to include("draw_shape")
    expect(job.send(:mcp_tool_names_for, "syrus-chat-deferred-sidecar")).to include("draw_shape", "read_workflow", "assign_job_to_epic")
    expect(job.send(:mcp_tool_names_for, "syrus-chat-deferred-sidecar")).not_to include("repo_info", "rename_chat", "pin_chat", "unpin_chat")
    expect(job.send(:mcp_tool_names_for, "unknown-sidecar")).to eq([])
  end

  it "captures Claude's canonical transcript when the result omits transcript data" do
    Dir.mktmpdir("syrus-chat-home") do |home|
      saved_home = ENV["HOME"]
      ENV["HOME"] = home
      transcript_path = ProviderSession.canonical_path_for(
        home: home,
        cwd: workspace_path,
        session_id: "chat-session-1"
      )
      FileUtils.mkdir_p(File.dirname(transcript_path))
      File.write(transcript_path, "{\"type\":\"system\"}\n")

      ChatTurnJob.agent_runner = ->(**_) {
        result_fixture(session_id: "chat-session-1")
      }

      described_class.perform_now(chat.id, user_message.id)

      expect(chat.reload.provider_session.transcript_jsonl).to eq("{\"type\":\"system\"}\n")
    ensure
      ENV["HOME"] = saved_home
    end
  end

  it "keeps the resumable session when optional normalized metadata persistence fails" do
    allow_any_instance_of(ProviderSession).to receive(:update!).and_wrap_original do |original, *args|
      attrs = args.first
      raise ActiveRecord::ValueTooLong, "normalized metadata too large" if attrs.is_a?(Hash) && attrs.key?(:normalized_messages)

      original.call(*args)
    end

    ChatTurnJob.agent_runner = ->(**_) {
      result_fixture(
        session_id: "chat-session-1",
        transcript_jsonl: "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"chat-session-1\"}\n"
      )
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(chat.reload.provider_session).to have_attributes(
      provider: "claude",
      session_id: "chat-session-1",
      transcript_jsonl: "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"chat-session-1\"}\n"
    )
  end

  it "skips oversized optional normalized session metadata" do
    huge_transcript = {
      type: "assistant",
      message: {
        content: [
          {
            type: "text",
            text: "x" * 300.kilobytes
          }
        ]
      }
    }.to_json

    ChatTurnJob.agent_runner = ->(**_) {
      result_fixture(
        session_id: "chat-session-1",
        transcript_jsonl: "#{huge_transcript}\n"
      )
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(chat.reload.provider_session).to have_attributes(
      provider: "claude",
      session_id: "chat-session-1",
      transcript_jsonl: "#{huge_transcript}\n",
      normalized_messages: nil
    )
  end

  it "passes effort_level to the agent runner when chat_effort is set" do
    chat.update!(chat_effort: "high")
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:effort_level]).to eq("high")
  end

  it "passes nil effort_level to the agent runner when chat_effort is not set" do
    received = {}
    ChatTurnJob.agent_runner = ->(**kwargs) {
      received.merge!(kwargs)
      result_fixture(session_id: "s1")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(received[:effort_level]).to be_nil
  end

  it "writes a system message and skips the agent when Claude credentials are missing" do
    user.update!(claude_oauth_token: nil)
    called = false
    ChatTurnJob.agent_runner = ->(**_) { called = true }

    described_class.perform_now(chat.id, user_message.id)

    expect(called).to eq(false)
    expect(chat.messages.last).to have_attributes(
      role: "system",
      content: include("text" => match(/Claude credentials are missing/))
    )
  end

  it "stores assistant messages in canonical content-blocks array format" do
    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("Here is the answer.", kind: "assistant_text")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    assistant_msg = chat.messages.find_by(role: "assistant")
    expect(assistant_msg.content).to eq([ { "type" => "text", "text" => "Here is the answer." } ])
  end

  it "accumulates thinking blocks and text blocks into one assistant message" do
    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("Reasoning...", kind: "thinking", thinking: "Reasoning...", signature: "sig-xyz")
      log_sink.call("Conclusion.", kind: "assistant_text")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    assistant_msg = chat.messages.find_by(role: "assistant")
    expect(assistant_msg.content).to eq([
      { "type" => "thinking", "thinking" => "Reasoning...", "signature" => "sig-xyz" },
      { "type" => "text", "text" => "Conclusion." }
    ])
    expect(chat.messages.where(role: "assistant").count).to eq(1)
  end

  it "omits signature from thinking block when it is absent" do
    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("Thinking...", kind: "thinking", thinking: "Thinking...", signature: nil)
      log_sink.call("Done.", kind: "assistant_text")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    block = chat.messages.find_by(role: "assistant").content.first
    expect(block).to eq({ "type" => "thinking", "thinking" => "Thinking..." })
    expect(block).not_to have_key("signature")
  end

  it "flushes accumulated assistant content before a tool_use message" do
    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("Thinking...", kind: "thinking", thinking: "Thinking...", signature: "s")
      log_sink.call("Using tool.", kind: "assistant_text")
      log_sink.call("● Read(...)", kind: "tool_call", tool_name: "Read", tool_input: { "file_path" => "/x" }, tool_use_id: "toolu_1")
      log_sink.call("content", kind: "tool_result", tool_name: "Read", tool_result_content: "content", tool_result_error: false, tool_use_id: "toolu_1")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    roles = chat.messages.order(:created_at, :id).pluck(:role)
    expect(roles).to eq(%w[user assistant tool_use tool_result])
  end

  it "stores tool_use messages in canonical content-blocks format with id, name, and input" do
    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("● propose_job(...)", kind: "tool_call",
                    tool_name: "propose_job",
                    tool_input: { "title" => "T" },
                    tool_use_id: "toolu_abc")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    tool_use_msg = chat.messages.find_by(role: "tool_use")
    expect(tool_use_msg.content).to eq({
      "type" => "tool_use",
      "id" => "toolu_abc",
      "name" => "propose_job",
      "input" => { "title" => "T" }
    })
    expect(tool_use_msg.tool_use_id).to eq("toolu_abc")
  end

  it "stores tool_result messages in canonical content-blocks format with type, tool_use_id, content, and is_error" do
    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("● Read(...)", kind: "tool_call", tool_name: "Read",
                    tool_input: { "file_path" => "/x" }, tool_use_id: "toolu_r1")
      log_sink.call("file content", kind: "tool_result", tool_name: "Read",
                    tool_result_content: [ { "type" => "text", "text" => "file content" } ],
                    tool_result_error: false, tool_use_id: "toolu_r1")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    tool_result_msg = chat.messages.find_by(role: "tool_result")
    expect(tool_result_msg.content).to eq({
      "type" => "tool_result",
      "tool_use_id" => "toolu_r1",
      "content" => [ { "type" => "text", "text" => "file content" } ],
      "is_error" => false
    })
    expect(tool_result_msg.tool_use_id).to eq("toolu_r1")
  end

  it "records chat MCP usage while preserving tool messages" do
    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("● repo_info(...)", kind: "tool_call",
                                      tool_name: "mcp__syrus-chat-sidecar__repo_info",
                                      tool_input: { "repo" => repository.slug },
                                      tool_use_id: "mcp_1")
      log_sink.call("ok", kind: "tool_result",
                          tool_name: "mcp__syrus-chat-sidecar__repo_info",
                          tool_result_content: { "slug" => repository.slug },
                          tool_result_error: false,
                          tool_use_id: "mcp_1")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    usage = McpToolUsage.sole
    expect(usage).to have_attributes(
      surface: "chat",
      provider: chat.effective_chat_provider,
      server_name: "syrus-chat-sidecar",
      normalized_tool_name: "repo_info",
      status: "completed",
      error: false,
      chat_session_id: chat.id,
      repository_id: repository.id,
      user_id: user.id,
      sidecar_mode: "stdio"
    )
    expect(chat.messages.where(role: %w[tool_use tool_result]).count).to eq(2)
  end

  it "preserves chat tool messages when MCP usage lookup is unavailable" do
    outage = ActiveRecord::ConnectionNotEstablished.new("mysql unavailable")

    allow(Rails.logger).to receive(:warn).and_call_original
    allow(McpToolUsage).to receive(:where).and_call_original
    allow(McpToolUsage).to receive(:where)
      .with(chat_session: chat, tool_use_id: "mcp_1")
      .and_raise(outage)

    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("● repo_info(...)", kind: "tool_call",
                                      tool_name: "mcp__syrus-chat-sidecar__repo_info",
                                      tool_input: { "repo" => repository.slug },
                                      tool_use_id: "mcp_1")
      log_sink.call("ok", kind: "tool_result",
                          tool_result_content: { "slug" => repository.slug },
                          tool_result_error: false,
                          tool_use_id: "mcp_1")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    expect {
      described_class.perform_now(chat.id, user_message.id)
    }.not_to raise_error

    expect(chat.messages.where(role: %w[tool_use tool_result]).count).to eq(2)
    expect(Rails.logger).to have_received(:warn)
      .with(a_string_matching(/chat transcript result record skipped: ActiveRecord::ConnectionNotEstablished: mysql unavailable/))
  end

  it "moves pending action cards from the initiating user message to the producing tool call" do
    job = Factories.job_record(repository: repository, pr_number: 17)
    pending_action = chat.pending_actions.create!(
      action: "rebase_job",
      payload: { "job_id" => job.id },
      reason: "Move the PR branch onto the current base.",
      requested_by: "agent"
    )
    user_message.update!(pending_action: pending_action)

    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("I will request the rebase.", kind: "assistant_text")
      log_sink.call("● rebase_job(...)", kind: "tool_call",
                    tool_name: "syrus-chat-sidecar.rebase_job",
                    tool_input: { "job_id" => job.id },
                    tool_use_id: "toolu_rebase")
      log_sink.call("Job rebase requires operator confirmation.", kind: "tool_result",
                    tool_name: "syrus-chat-sidecar.rebase_job",
                    tool_result_content: JSON.generate(
                      pending_action_id: pending_action.id,
                      state: "pending",
                      message: "Job rebase requires operator confirmation."
                    ),
                    tool_result_error: false,
                    tool_use_id: "toolu_rebase")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    tool_use_msg = chat.messages.find_by!(role: "tool_use", tool_use_id: "toolu_rebase")
    expect(tool_use_msg.pending_action).to eq(pending_action)
    expect(user_message.reload.pending_action).to be_nil
    expect(pending_action.reload.message).to eq(tool_use_msg)
  end

  it "anchors multiple pending actions in one turn to their own producing tool calls" do
    rebase_job = Factories.job_record(repository: repository, pr_number: 17)
    retry_job = Factories.job_record(repository: repository, issue_number: 43)
    rebase_action = chat.pending_actions.create!(
      action: "rebase_job",
      payload: { "job_id" => rebase_job.id },
      reason: "Move the PR branch onto the current base.",
      requested_by: "agent"
    )
    retry_action = chat.pending_actions.create!(
      action: "retry_job",
      payload: { "job_id" => retry_job.id },
      requested_by: "agent"
    )
    user_message.update!(pending_action: retry_action)

    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("● rebase_job(...)", kind: "tool_call",
                    tool_name: "syrus-chat-sidecar.rebase_job",
                    tool_input: { "job_id" => rebase_job.id },
                    tool_use_id: "toolu_rebase")
      log_sink.call("{}", kind: "tool_result",
                    tool_name: "syrus-chat-sidecar.rebase_job",
                    tool_result_content: {
                      "pending_action_id" => rebase_action.id,
                      "state" => "pending"
                    },
                    tool_result_error: false,
                    tool_use_id: "toolu_rebase")
      log_sink.call("● retry_job(...)", kind: "tool_call",
                    tool_name: "syrus-chat-sidecar.retry_job",
                    tool_input: { "job_id" => retry_job.id },
                    tool_use_id: "toolu_retry")
      log_sink.call("{}", kind: "tool_result",
                    tool_name: "syrus-chat-sidecar.retry_job",
                    tool_result_content: [
                      {
                        "type" => "text",
                        "text" => JSON.generate(
                          pending_action_id: retry_action.id,
                          state: "pending"
                        )
                      }
                    ],
                    tool_result_error: false,
                    tool_use_id: "toolu_retry")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    rebase_message = chat.messages.find_by!(role: "tool_use", tool_use_id: "toolu_rebase")
    retry_message = chat.messages.find_by!(role: "tool_use", tool_use_id: "toolu_retry")
    expect(rebase_action.reload).to have_attributes(tool_call_message: rebase_message, tool_use_id: "toolu_rebase")
    expect(retry_action.reload).to have_attributes(tool_call_message: retry_message, tool_use_id: "toolu_retry")
    expect(user_message.reload.pending_action).to be_nil
  end

  it "anchors pending actions from symbol-keyed hash tool results" do
    job = Factories.job_record(repository: repository)
    pending_action = chat.pending_actions.create!(
      action: "cancel_job",
      payload: { "job_id" => job.id },
      requested_by: "agent"
    )

    ChatTurnJob.agent_runner = ->(log_sink:, **_) {
      log_sink.call("● cancel_job(...)", kind: "tool_call",
                    tool_name: "syrus-chat-sidecar.cancel_job",
                    tool_input: { "job_id" => job.id },
                    tool_use_id: "toolu_cancel")
      log_sink.call("{}", kind: "tool_result",
                    tool_name: "syrus-chat-sidecar.cancel_job",
                    tool_result_content: { pending_action_id: pending_action.id, state: "pending" },
                    tool_result_error: false,
                    tool_use_id: "toolu_cancel")
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    tool_use_msg = chat.messages.find_by!(role: "tool_use", tool_use_id: "toolu_cancel")
    expect(pending_action.reload).to have_attributes(tool_call_message: tool_use_msg, tool_use_id: "toolu_cancel")
  end

  it "flushes partial assistant content before the cancellation system message on stop" do
    ChatTurnJob.agent_runner = ->(log_sink:, stop_requested:, **_) {
      log_sink.call("Working...", kind: "thinking", thinking: "Working...", signature: "s")
      log_sink.call("In progress.", kind: "assistant_text")
      chat.update!(stop_requested_at: 1.second.from_now)

      expect(stop_requested.call).to eq(true)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    roles = chat.messages.order(:created_at, :id).pluck(:role)
    system_idx = roles.index("system")
    assistant_idx = roles.index("assistant")
    expect(assistant_idx).to be < system_idx, "assistant message should precede the cancellation system message"
    expect(chat.messages.find_by(role: "system").content["text"]).to eq("Cancelled by operator.")
  end

  it "polls stop_requested_at between stream events and records cancellation" do
    ChatTurnJob.agent_runner = ->(log_sink:, stop_requested:, **_) {
      log_sink.call("Working...", kind: "assistant_text")
      chat.update!(stop_requested_at: 1.second.from_now)

      expect(stop_requested.call).to eq(true)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(chat.messages.order(:created_at).pluck(:role, :content)).to include(
      [ "system", { "text" => "Cancelled by operator." } ]
    )
  end

  it "throttles repeated runner-side stop checks" do
    reload_count = 0
    in_runner = false
    checks = []
    allow_any_instance_of(ChatSession).to receive(:reload).and_wrap_original do |method|
      reload_count += 1 if in_runner
      method.call
    end
    ChatTurnJob.agent_runner = ->(stop_requested:, **_) {
      in_runner = true
      5.times { checks << stop_requested.call }
      chat.update!(stop_requested_at: 1.second.from_now)
      travel 2.seconds
      checks << stop_requested.call
      in_runner = false
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(checks).to eq([ false, false, false, false, false, true ])
    expect(reload_count).to be < 5
  end

  it "clears stale stop requests at turn start" do
    chat.update!(stop_requested_at: 5.minutes.ago)
    ChatTurnJob.agent_runner = ->(stop_requested:, **_) {
      expect(stop_requested.call).to eq(false)
      result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
    }

    described_class.perform_now(chat.id, user_message.id)

    expect(chat.reload.stop_requested_at).to be_nil
  end

  describe "persistent MCP transport (chat routing)" do
    let(:daemon_health_url) { "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}#{PersistentMcpDaemon::HEALTH_PATH}" }
    let(:daemon_mcp_url) { "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}#{PersistentMcpDaemon::MCP_PATH}" }

    def mark_agent_busy!(chat_session, workdir: workspace_path)
      SpawnedProcess.create!(
        chat_session: chat_session,
        kind: "agent",
        command: "codex exec",
        hostname: "worker-1",
        pid: 12_345,
        started_at: Time.current,
        workdir: workdir.to_s
      )
    end

    def set_persistent_mcp_feature(enabled)
      feature = Feature.find_or_create_by!(slug: "persistent_mcp_sidecar") do |record|
        record.category = "Labs"
        record.name = "Persistent MCP sidecar"
      end
      feature.update!(enabled: enabled)
      Feature.clear_enabled_cache!("persistent_mcp_sidecar")
    end

    def stub_healthy_daemon!
      stub_request(:get, daemon_health_url).to_return(
        status: 200,
        body: { status: "ok", identity: { worker_id: "w1" }, capabilities: [ "chat_tools" ] }.to_json
      )
    end

    it "selects proxy-backed stdio fallback when the feature is disabled" do
      set_persistent_mcp_feature(false)
      config = nil
      ChatTurnJob.agent_runner = ->(**kwargs) {
        config = JSON.parse(File.read(kwargs.fetch(:mcp_config)))
        result_fixture(session_id: "s1")
      }

      described_class.perform_now(chat.id, user_message.id)

      expect(config.dig("mcpServers", "syrus-chat-sidecar", "type")).to eq("stdio")
      expect(config.dig("mcpServers", "syrus-chat-deferred-sidecar", "type")).to eq("stdio")
      expect(config.dig("mcpServers", "syrus-chat-sidecar", "command")).to eq(Rails.root.join("bin/syrus-mcp-proxy").to_s)
      expect(config.dig("mcpServers", "syrus-chat-sidecar", "env", "SYRUS_MCP_PROXY_URL")).to match(%r{\Ahttp://127\.0\.0\.1:\d+/mcp\z})
      artifact = chat.reload.artifact("mcp_transport")
      expect(artifact).to include(
        "transport" => "stdio",
        "reason" => "feature_disabled",
        "stdio_fallback" => "proxy"
      )
      expect(artifact.dig("exposed_tools", "essential")).to include(
        "count" => be_positive,
        "names" => include("list_jobs")
      )
      expect(artifact.dig("exposed_tools", "deferred")).to include(
        "count" => be_positive,
        "names" => include("read_workflow")
      )
    end

    it "routes both tiers through the persistent daemon with distinct signed per-tier tokens when it is healthy" do
      set_persistent_mcp_feature(true)
      stub_healthy_daemon!
      config = nil
      ChatTurnJob.agent_runner = ->(**kwargs) {
        config = JSON.parse(File.read(kwargs.fetch(:mcp_config)))
        result_fixture(session_id: "s1")
      }

      described_class.perform_now(chat.id, user_message.id)

      essential = config.dig("mcpServers", "syrus-chat-sidecar")
      deferred = config.dig("mcpServers", "syrus-chat-deferred-sidecar")
      expect(essential["type"]).to eq("http")
      expect(essential["url"]).to eq("http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}#{PersistentMcpDaemon::MCP_PATH}")
      expect(essential["alwaysLoad"]).to eq(true)
      expect(deferred["type"]).to eq("http")
      expect(deferred["alwaysLoad"]).to eq(false)

      essential_token = essential.dig("headers", PersistentMcpDaemon::INVOCATION_CONTEXT_HEADER)
      deferred_token = deferred.dig("headers", PersistentMcpDaemon::INVOCATION_CONTEXT_HEADER)
      expect(essential_token).to be_present
      expect(deferred_token).to be_present
      expect(essential_token).not_to eq(deferred_token)

      mark_agent_busy!(chat)
      resolved_essential = McpInvocationContext.resolve(essential_token, worker_id: "w1")
      expect(resolved_essential.tier).to eq("essential")
      expect(resolved_essential.tool_context.chat_session).to eq(chat)
      resolved_deferred = McpInvocationContext.resolve(deferred_token, worker_id: "w1")
      expect(resolved_deferred.tier).to eq("deferred")

      expect(chat.reload.artifact("mcp_transport")).to include("transport" => "persistent")
    end

    it "records the daemon-advertised inventory and makes resolver drift visible" do
      set_persistent_mcp_feature(true)
      stub_healthy_daemon!
      expected_essential = Mcp::Sidecar.chat_tool_names(chat, tier: :essential)
      expected_deferred = Mcp::Sidecar.chat_tool_names(chat, tier: :deferred)
      omitted = expected_essential.first
      unexpected = "unsafe_plugin_tool"
      stub_request(:post, daemon_mcp_url).with do |request|
        JSON.parse(request.body)["id"] == "tool-inventory-essential" &&
          request.headers[PersistentMcpDaemon::INVOCATION_CONTEXT_HEADER].present?
      end.to_return(
        status: 200,
        body: { jsonrpc: "2.0", id: "tool-inventory-essential", result: {
          tools: (expected_essential - [ omitted ] + [ unexpected ]).map { |name| { name: name } }
        } }.to_json
      )
      stub_request(:post, daemon_mcp_url).with do |request|
        JSON.parse(request.body)["id"] == "tool-inventory-deferred" &&
          request.headers[PersistentMcpDaemon::INVOCATION_CONTEXT_HEADER].present?
      end.to_return(
        status: 200,
        body: { jsonrpc: "2.0", id: "tool-inventory-deferred", result: {
          tools: expected_deferred.map { |name| { name: name } }
        } }.to_json
      )
      allow(Rails.logger).to receive(:warn).and_call_original
      ChatTurnJob.agent_runner = ->(**_) { result_fixture(session_id: "s1") }

      described_class.perform_now(chat.id, user_message.id)

      artifact = chat.reload.artifact("mcp_transport")
      expect(artifact).to include("transport" => "persistent", "tool_surface_match" => false)
      expect(artifact.dig("expected_tools", "essential", "names")).to include(omitted)
      expect(artifact.dig("exposed_tools", "essential", "names")).not_to include(omitted)
      expect(artifact.dig("exposed_tools", "essential", "names")).to include(unexpected)
      expect(artifact.dig("tool_surface_comparison", "essential")).to include(
        "match" => false,
        "missing" => [ omitted ],
        "unexpected" => [ unexpected ]
      )
      expect(artifact.dig("tool_surface_comparison", "deferred", "match")).to be(true)
      expect(Rails.logger).to have_received(:warn).with(a_string_including("tool_surface_mismatch="))
    end

    it "skips transcript-derived MCP usage recording for a persistent-transport turn, leaving the daemon's own dispatch boundary as the authoritative source" do
      set_persistent_mcp_feature(true)
      stub_healthy_daemon!
      ChatTurnJob.agent_runner = ->(log_sink:, **_) {
        log_sink.call("● repo_info(...)", kind: "tool_call",
                                        tool_name: "mcp__syrus-chat-sidecar__repo_info",
                                        tool_input: { "repo" => repository.slug },
                                        tool_use_id: "mcp_1")
        log_sink.call("ok", kind: "tool_result",
                            tool_name: "mcp__syrus-chat-sidecar__repo_info",
                            tool_result_content: { "slug" => repository.slug },
                            tool_result_error: false,
                            tool_use_id: "mcp_1")
        result_fixture(session_id: "chat-session-1", transcript_jsonl: "x")
      }

      described_class.perform_now(chat.id, user_message.id)

      expect(McpToolUsage.count).to eq(0)
      expect(chat.messages.where(role: %w[tool_use tool_result]).count).to eq(2)
    end

    it "falls back to stdio with visible diagnostics when the daemon is unreachable" do
      set_persistent_mcp_feature(true)
      stub_request(:get, daemon_health_url).to_raise(Errno::ECONNREFUSED)
      allow(Rails.logger).to receive(:warn).and_call_original
      config = nil
      ChatTurnJob.agent_runner = ->(**kwargs) {
        config = JSON.parse(File.read(kwargs.fetch(:mcp_config)))
        result_fixture(session_id: "s1")
      }

      described_class.perform_now(chat.id, user_message.id)

      expect(config.dig("mcpServers", "syrus-chat-sidecar", "type")).to eq("stdio")
      expect(config.dig("mcpServers", "syrus-chat-sidecar", "command")).to eq(Rails.root.join("bin/syrus-mcp-proxy").to_s)
      expect(config.dig("mcpServers", "syrus-chat-sidecar", "env", "SYRUS_MCP_PROXY_URL")).to match(%r{\Ahttp://127\.0\.0\.1:\d+/mcp\z})
      artifact = chat.reload.artifact("mcp_transport")
      expect(artifact["transport"]).to eq("stdio")
      expect(artifact["reason"]).to match(/\Adaemon_unreachable: /)
      expect(artifact["stdio_fallback"]).to eq("proxy")
      expect(Rails.logger).to have_received(:warn).with(a_string_matching(/mcp_transport=stdio chat_id=#{chat.id} reason=daemon_unreachable/))
    end

    it "routes Codex chats through the persistent daemon with stdio proxy entries" do
      codex_user = Factories.user(codex_api_key: "sk-test", github_token: "ghp-test", chat_provider: "codex")
      codex_repository = Factories.repository(user: codex_user, owner: "acme", name: "codex-widgets", default_branch: "main")
      codex_chat = ChatSession.create!(repository: codex_repository, user: codex_user)
      codex_message = codex_chat.messages.create!(role: "user", content: { text: "hi" })
      codex_workspace_path = workspace_root.join("codex-persistent-chat")
      allow(ChatWorkspace).to receive(:path_for).with(codex_chat).and_return(codex_workspace_path)
      allow(ChatWorkspace).to receive(:ensure_root!).with(codex_chat).and_return(codex_workspace_path)

      set_persistent_mcp_feature(true)
      stub_healthy_daemon!
      received = {}
      ChatTurnJob.agent_runner = ->(**kwargs) {
        received.merge!(kwargs)
        result_fixture(session_id: "s1")
      }

      described_class.perform_now(codex_chat.id, codex_message.id)

      servers = received[:mcp_servers]
      expect(servers["syrus-chat-sidecar"]).to include(
        command: Rails.root.join("bin/syrus-mcp-proxy").to_s,
        args: [],
        required: true
      )
      expect(servers["syrus-chat-deferred-sidecar"]).to include(
        command: Rails.root.join("bin/syrus-mcp-proxy").to_s,
        args: [],
        required: false
      )
      essential_token = servers.dig("syrus-chat-sidecar", :env, "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")
      deferred_token = servers.dig("syrus-chat-deferred-sidecar", :env, "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")
      expect(servers.dig("syrus-chat-sidecar", :env, "SYRUS_MCP_PROXY_URL"))
        .to eq("http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}#{PersistentMcpDaemon::MCP_PATH}")
      expect(essential_token).to be_present
      expect(deferred_token).to be_present
      expect(essential_token).not_to eq(deferred_token)

      mark_agent_busy!(codex_chat, workdir: codex_workspace_path)
      resolved_essential = McpInvocationContext.resolve(essential_token, worker_id: "w1")
      expect(resolved_essential.tier).to eq("essential")
      expect(resolved_essential.provider).to eq("codex")
      resolved_deferred = McpInvocationContext.resolve(deferred_token, worker_id: "w1")
      expect(resolved_deferred.tier).to eq("deferred")

      artifact = codex_chat.reload.artifact("mcp_transport")
      expect(artifact["transport"]).to eq("persistent")
    end
  end

  def result_fixture(**overrides)
    attrs = {
      turns: 1,
      exit_status: 0,
      timed_out: false,
      is_error: false,
      outcome: "success",
      final_text: nil,
      session_id: nil
    }.merge(overrides)
    AgentInvocation::Result.new(**attrs)
  end

  def stub_claude_process(session_ids:)
    ids = Queue.new
    Array(session_ids).each { |session_id| ids << session_id }
    allow(Open3).to receive(:popen2e) do |_env, *args, **_opts, &blk|
      in_rd, in_wr = IO.pipe
      rd, wr = IO.pipe
      session_id = ids.pop
      [
        { type: "system", subtype: "init", session_id: session_id },
        { type: "result", num_turns: 1, is_error: false, subtype: "success", result: "done", usage: {} }
      ].each do |event|
        wr.write(event.to_json)
        wr.write("\n")
      end
      wr.close
      fake_wait = Struct.new(:value, :pid).new(Struct.new(:exitstatus).new(0), 0)
      blk.call(in_wr, rd, fake_wait)
      in_rd.read
      in_rd.close
      rd.close
    end
  end
end
