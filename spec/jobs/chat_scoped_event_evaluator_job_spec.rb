require "rails_helper"

RSpec.describe ChatScopedEventEvaluatorJob do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:chat_session) { ChatSession.create!(user: user, chat_provider: "claude") }
  let(:event) do
    ChatScopedEvent.create!(
      chat_session: chat_session,
      source_kind: "insight_created",
      payload: { "summary" => "New insight" }
    )
  end

  around do |example|
    original_runner = ChatEventEvaluator.runner
    example.run
  ensure
    ChatEventEvaluator.runner = original_runner
  end

  def successful_evaluator_runner
    lambda do |**|
      Struct.new(:final_text).new(JSON.generate(decision: "no_op", reason: "not actionable", urgency: 0.0, confidence: 1.0))
    end
  end

  it "evaluates a persisted Codex chat through the real job entry point" do
    chat_session.update!(chat_provider: "codex")
    chat_session.messages.create!(role: "user", content: { "text" => "Tell me if this needs attention." })
    ChatEventEvaluator.runner = successful_evaluator_runner

    described_class.perform_now(event.id, chat_session.id)

    expect(event.reload).to be_evaluator_completed
    expect(event.evaluator_result).to include("decision" => "no_op")
  end

  it "evaluates a legacy persisted chat with a null provider through its effective provider" do
    legacy_chat = ChatSession.create!(user: user, chat_provider: "claude")
    legacy_event = ChatScopedEvent.create!(
      chat_session: legacy_chat,
      source_kind: "insight_created",
      payload: { "summary" => "New insight" }
    )
    relation = instance_double(ActiveRecord::Relation, find_by: legacy_event)
    allow(ChatScopedEvent).to receive(:includes).with(:chat_session).and_return(relation)
    allow(legacy_chat).to receive(:chat_provider).and_return(nil)
    ChatEventEvaluator.runner = successful_evaluator_runner

    expect(legacy_chat.chat_provider).to be_nil
    expect(legacy_chat.effective_chat_provider).to eq("claude")

    described_class.perform_now(legacy_event.id, legacy_chat.id)

    expect(legacy_event.reload).to be_evaluator_completed
    expect(legacy_event.evaluator_result).to include("decision" => "no_op")
    expect(legacy_event.evaluator_result).not_to have_key("failure")
  end

  it "evaluates every registered canonical provider once, including a scheduled retry" do
    PluginRecord.find_or_create_by!(name: "muse_agent").update!(enabled: true, default_enabled: false, disableable: true)
    ChatEventEvaluator.runner = successful_evaluator_runner

    ChatProviders.provider_keys.each do |provider|
      candidate_chat = ChatSession.create!(user: user, chat_provider: provider)
      candidate_event = ChatScopedEvent.create!(
        chat_session: candidate_chat,
        source_kind: "insight_created",
        payload: { "summary" => "New insight" }
      )
      candidate_event.record_evaluator_failure!("transient failure")

      perform_enqueued_jobs { ChatScopedEventRetryFailedJob.perform_now }
      described_class.perform_now(candidate_event.id, candidate_chat.id)

      expect(candidate_event.reload).to be_evaluator_completed
      expect(candidate_event.evaluator_result["decision"]).to eq("no_op")
    end
  end

  it "records invalid persisted providers as attributed terminal outcomes without retrying" do
    [ "oracle", "", "Codex", "removed-provider" ].each do |provider|
      invalid_chat = ChatSession.create!(user: user, chat_provider: "claude")
      connection = ChatSession.connection
      connection.execute(
        "UPDATE chat_sessions SET chat_provider = #{connection.quote(provider)} WHERE id = #{invalid_chat.id}"
      )
      invalid_chat.reload
      invalid_event = ChatScopedEvent.create!(
        chat_session: invalid_chat,
        source_kind: "insight_created",
        payload: { "summary" => "New insight" }
      )

      expect {
        described_class.perform_now(invalid_event.id, invalid_chat.id)
      }.not_to raise_error

      failure = invalid_event.reload.evaluator_result.fetch("failure")
      expect(invalid_event).to be_evaluator_completed
      expect(failure).to include(
        "provider" => provider,
        "chat_session_id" => invalid_chat.id,
        "chat_scoped_event_id" => invalid_event.id,
        "terminal" => true
      )
      expect {
        ChatScopedEventRetryFailedJob.perform_now
      }.not_to have_enqueued_job(described_class).with(invalid_event.id, invalid_chat.id)
    end
  end

  it "does not repeat semantic evaluation or side effects when the same event is retried" do
    calls = 0
    ChatEventEvaluator.runner = lambda do |**|
      calls += 1
      Struct.new(:final_text).new(JSON.generate(decision: "respond", reason: "operator asked", urgency: 0.5, confidence: 1.0))
    end

    expect {
      described_class.perform_now(event.id, chat_session.id)
      described_class.perform_now(event.id, chat_session.id)
    }.to change(ChatWakeup, :count).by(1)

    expect(calls).to eq(1)
  end

  it "evaluates the scoped event for the target chat" do
    evaluator = instance_double(ChatEventEvaluator, call: { "decision" => "no_op" })
    allow(ChatEventEvaluator).to receive(:new)
      .with(event: event, chat_session: chat_session)
      .and_return(evaluator)

    described_class.perform_now(event.id, chat_session.id)

    expect(evaluator).to have_received(:call)
  end

  it "records no-op decisions without creating a visible wakeup turn" do
    event.update!(
      source_kind: "pull_request_merged",
      payload: { "kind" => "pull_request_merged", "severity" => "info", "summary" => "PR merged cleanly" }
    )
    evaluator = instance_double(ChatEventEvaluator, call: { "decision" => "no_op", "reason" => "harmless merge event" })
    allow(ChatEventEvaluator).to receive(:new).and_return(evaluator)

    expect {
      described_class.perform_now(event.id, chat_session.id)
    }.not_to change(ChatMessage, :count)

    expect(chat_session.wakeups).to be_empty
    expect(event.reload).to be_dismissed
    expect(event.dismissal_reason).to eq("harmless merge event")
  end

  it "creates a structured wakeup for actionable evaluator decisions" do
    result = {
      "decision" => "act",
      "reason" => "critical failure needs inspection",
      "urgency" => 1.0,
      "confidence" => 0.9,
      "handoff_prompt" => "Inspect the failed workflow and propose the next action."
    }
    evaluator = instance_double(ChatEventEvaluator, call: result)
    allow(ChatEventEvaluator).to receive(:new).and_return(evaluator)

    described_class.perform_now(event.id, chat_session.id)

    wakeup = chat_session.wakeups.last
    expect(wakeup.prompt).to include("Before acting, read current Syrus state", "unless the chat's owner has told you otherwise")
    expect(wakeup.prompt).not_to include("process. The event data below may be stale")
    expect(wakeup.prompt).to include("Inspect the failed workflow")
    expect(wakeup.metadata).to include(
      "source" => "scoped_event_wakeup",
      "kind" => "scoped_event_evaluator_handoff",
      "scoped_event_wakeup" => true,
      "scoped_event_id" => event.id,
      "evaluator_decision" => result
    )
    expect(wakeup.metadata).not_to have_key("supervisor_event")
    expect(wakeup.metadata["scoped_event"]).to include("summary" => "New insight", "scoped_event_id" => event.id)
    expect(event.reload.delivery_state).to eq("enqueued")
  end

  describe "judgment on widened success-kind events" do
    def stub_provider_watching_for(cue)
      ChatEventEvaluator.runner = lambda do |**kwargs|
        watched = kwargs.fetch(:transcript_jsonl).to_s.include?(cue)
        decision = watched ? "respond" : "no_op"
        reason = watched ? "operator explicitly asked to be told" : "nothing in transcript suggests interest"
        Struct.new(:final_text).new(JSON.generate(decision: decision, reason: reason, urgency: watched ? 0.6 : 0.1, confidence: 0.8))
      end
    end

    it "creates a real wakeup for a success event the operator explicitly asked to hear about" do
      chat_session.messages.create!(role: "user", content: { "text" => "Sounds good — let me know when this lands." })
      event.update!(
        source_kind: "job_implemented",
        payload: { "kind" => "job_implemented", "severity" => "info", "summary" => "Opened the PR" }
      )
      stub_provider_watching_for("let me know when this lands")

      described_class.perform_now(event.id, chat_session.id)

      expect(event.reload.delivery_state).to eq("enqueued")
      expect(event.evaluator_result["decision"]).to eq("respond")
      wakeup = chat_session.wakeups.last
      expect(wakeup).to be_present
      expect(wakeup.metadata["evaluator_decision"]["reason"]).to eq("operator explicitly asked to be told")
    end

    it "stays no_op for the same success-event kind when nothing in the chat shows the operator is watching" do
      chat_session.messages.create!(role: "user", content: { "text" => "Thanks, let's move on to the login page redesign next." })
      event.update!(
        source_kind: "job_implemented",
        payload: { "kind" => "job_implemented", "severity" => "info", "summary" => "Opened the PR" }
      )
      stub_provider_watching_for("let me know when this lands")

      expect {
        described_class.perform_now(event.id, chat_session.id)
      }.not_to change(ChatWakeup, :count)

      expect(event.reload).to be_dismissed
      expect(event.evaluator_result["decision"]).to eq("no_op")
    end
  end

  it "ignores a mismatched target chat" do
    other_chat = ChatSession.create!(user: user, chat_provider: "claude")
    allow(ChatEventEvaluator).to receive(:new)

    described_class.perform_now(event.id, other_chat.id)

    expect(ChatEventEvaluator).not_to have_received(:new)
  end

  it "does not evaluate events for a soft-deleted chat" do
    event
    chat_session.update_column(:deleted_at, Time.current)
    allow(ChatEventEvaluator).to receive(:new)

    described_class.perform_now(event.id, chat_session.id)

    expect(ChatEventEvaluator).not_to have_received(:new)
  end

  it "retries failed evaluator events" do
    event.record_evaluator_failure!("JSON::ParserError: evaluator did not return JSON")
    evaluator = instance_double(ChatEventEvaluator, call: { "decision" => "no_op", "reason" => "handled on retry" })
    allow(ChatEventEvaluator).to receive(:new)
      .with(event: event, chat_session: chat_session)
      .and_return(evaluator)

    described_class.perform_now(event.id, chat_session.id)

    expect(evaluator).to have_received(:call)
  end

  it "does not duplicate visible wakeups when an actionable completed event is retried" do
    event.record_evaluator_result!(
      "decision" => "respond",
      "reason" => "operator should know",
      "handoff_prompt" => "Report the event."
    )

    expect {
      described_class.perform_now(event.id, chat_session.id)
      described_class.perform_now(event.id, chat_session.id)
    }.to change(ChatWakeup, :count).by(1)

    expect(event.reload.delivery_state).to eq("enqueued")
  end

  it "skips already delivered scoped events" do
    event.update!(
      delivery_state: "delivered",
      delivered_at: Time.current,
      evaluator_state: "completed",
      evaluator_result: { "decision" => "act" }
    )
    allow(ChatEventEvaluator).to receive(:new)

    described_class.perform_now(event.id, chat_session.id)

    expect(ChatEventEvaluator).not_to have_received(:new)
  end
end
