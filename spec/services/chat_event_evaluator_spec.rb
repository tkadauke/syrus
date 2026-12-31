require "rails_helper"

RSpec.describe ChatEventEvaluator do
  Result = Struct.new(:final_text, keyword_init: true)

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, chat_provider: "claude") }
  let_it_be(:event) do
    ChatScopedEvent.create!(
      chat_session: chat_session,
      repository: repository,
      source_kind: "job_failed",
      payload: { "summary" => "Job failed", "severity" => "warning" }
    )
  end

  def message(role, text, **attrs)
    chat_session.messages.create!(
      role: role,
      content: { "text" => text },
      **attrs
    )
  end

  it "clones the full persisted transcript when caps are not needed" do
    message("user", "first request")
    message("assistant", "first answer")
    message("user", "latest request")

    calls = []
    runner = lambda do |**kwargs|
      calls << kwargs
      Result.new(final_text: JSON.generate(decision: "no_op", reason: "covered", urgency: 0, confidence: 0.9))
    end

    result = described_class.new(event: event, chat_session: chat_session, runner: runner).call

    expect(result.dig("context_clone", "capped")).to eq(false)
    expect(result.dig("context_clone", "cloned_message_count")).to eq(3)
    expect(calls.first.fetch(:transcript_jsonl)).to include("first request", "first answer", "latest request")
  end

  it "identifies proposal events by slug and title without exposing the internal proposal id" do
    proposal = chat_session.proposals.create!(
      slug: "fix-proposal-references",
      title: "Fix proposal references",
      body: "Use operator-visible names."
    )
    event.update!(proposal: proposal)
    calls = []
    runner = lambda do |**kwargs|
      calls << kwargs
      Result.new(final_text: JSON.generate(decision: "no_op", reason: "covered", urgency: 0, confidence: 0.9))
    end

    described_class.new(event: event, chat_session: chat_session, runner: runner).call

    prompt = calls.first.fetch(:prompt)
    expect(prompt).to include(%("slug": "#{proposal.slug}"))
    expect(prompt).to include(%("title": "#{proposal.title}"))
    expect(prompt).not_to include(%("proposal_id": #{proposal.id}))
  end

  it "excludes deleted messages from the cloned evaluator transcript" do
    message("user", "active request")
    message("assistant", "deleted secret", deleted_at: Time.current)
    message("assistant", "active answer")

    calls = []
    runner = lambda do |**kwargs|
      calls << kwargs
      Result.new(final_text: JSON.generate(decision: "no_op", reason: "covered", urgency: 0, confidence: 0.9))
    end

    result = described_class.new(event: event, chat_session: chat_session, runner: runner).call
    transcript = calls.first.fetch(:transcript_jsonl)

    expect(result.dig("context_clone", "source_message_count")).to eq(2)
    expect(result.dig("context_clone", "cloned_message_count")).to eq(2)
    expect(transcript).to include("active request", "active answer")
    expect(transcript).not_to include("deleted secret")
  end

  it "falls back to the latest capped message window and trims oversized content" do
    stub_const("#{described_class}::MAX_MESSAGES", 3)
    stub_const("#{described_class}::MAX_TRANSCRIPT_BYTES", 500)

    message("user", "old request")
    message("assistant", "middle answer")
    chat_session.messages.create!(
      role: "tool_result",
      content: { "result" => "x" * 5_000, "is_error" => false },
      tool_use_id: "toolu_1"
    )
    message("user", "new request")

    calls = []
    runner = lambda do |**kwargs|
      calls << kwargs
      Result.new(final_text: JSON.generate(decision: "respond", reason: "needs visibility", urgency: 0.6, confidence: 0.8, handoff_prompt: "Summarize it."))
    end

    result = described_class.new(event: event, chat_session: chat_session, runner: runner).call
    transcript = calls.first.fetch(:transcript_jsonl)

    expect(result.dig("context_clone", "message_cap_applied")).to eq(true)
    expect(result.dig("context_clone", "byte_cap_applied")).to eq(true)
    expect(result.dig("context_clone", "cloned_message_count")).to eq(3)
    expect(transcript).not_to include("old request")
    expect(transcript).to include("new request", "disposable evaluator transcript byte cap")
  end

  it "detects capped context without counting the whole chat" do
    stub_const("#{described_class}::MAX_MESSAGES", 3)
    4.times { |index| message(index.even? ? "user" : "assistant", "message #{index}") }
    runner = lambda do |**_kwargs|
      Result.new(final_text: JSON.generate(decision: "no_op", reason: "covered", urgency: 0, confidence: 0.9))
    end

    queries = capture_sql { described_class.new(event: event, chat_session: chat_session, runner: runner).call }

    expect(queries.grep(/COUNT\\(\\*\\).*chat_messages/i)).to be_empty
    expect(event.reload.evaluator_result.dig("context_clone", "message_cap_applied")).to eq(true)
  end

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      queries << sql unless payload[:name] == "SCHEMA" || sql.include?("sqlite_master")
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  it "persists a no-op evaluator result without mutating the live provider session" do
    live_session = chat_session.create_provider_session!(
      provider: "claude",
      session_id: "live-session",
      transcript_jsonl: "{\"type\":\"system\"}\n"
    )
    message("user", "hello")

    runner = lambda do |**_kwargs|
      Result.new(final_text: JSON.generate(decision: "no_op", reason: "duplicate event", urgency: 0.1, confidence: 1.0))
    end

    described_class.new(event: event, chat_session: chat_session, runner: runner).call

    event.reload
    expect(event.evaluator_state).to eq("completed")
    expect(event.evaluator_result).to include("decision" => "no_op", "reason" => "duplicate event")
    expect(event.evaluated_at).to be_present
    expect(chat_session.reload.provider_session).to eq(live_session)
    expect(chat_session.provider_session.session_id).to eq("live-session")
    expect(ProviderSession.where(resumable: chat_session).count).to eq(1)
  end

  it "counts each evaluator execution toward the retry budget" do
    runner = lambda do |**_kwargs|
      Result.new(final_text: JSON.generate(decision: "no_op", reason: "covered", urgency: 0, confidence: 0.9))
    end

    expect {
      described_class.new(event: event, chat_session: chat_session, runner: runner).call
    }.to change { event.reload.evaluator_attempts }.from(0).to(1)
  end

  %w[job_implemented pr_merged epic_completed main_recovered].each do |kind|
    it "invokes the evaluator agent for the success-kind event #{kind} instead of auto-skipping it" do
      event.update!(
        source_kind: kind,
        payload: { "kind" => kind, "severity" => "info", "summary" => "#{kind} happened" }
      )
      calls = []
      runner = lambda do |**kwargs|
        calls << kwargs
        Result.new(final_text: JSON.generate(decision: "no_op", reason: "nothing in transcript suggests interest", urgency: 0.1, confidence: 0.8))
      end

      result = described_class.new(event: event, chat_session: chat_session, runner: runner).call

      expect(calls.size).to eq(1)
      expect(result).to include(
        "decision" => "no_op",
        "reason" => "nothing in transcript suggests interest",
        "submitted_via" => "json_text"
      )
    end
  end

  it "still invokes the evaluator agent for warning and error events" do
    calls = []
    runner = lambda do |**kwargs|
      calls << kwargs
      Result.new(final_text: JSON.generate(decision: "respond", reason: "needs attention", urgency: 0.5, confidence: 0.8))
    end

    result = described_class.new(event: event, chat_session: chat_session, runner: runner).call

    expect(calls.size).to eq(1)
    expect(result).to include("decision" => "respond", "reason" => "needs attention")
  end

  it "accepts a structured MCP tool decision even when final text is malformed" do
    runner = lambda do |**kwargs|
      kwargs.fetch(:event).update!(
        evaluator_result: {
          "decision" => "act",
          "reason" => "tool submitted the decision",
          "urgency" => 0.8,
          "confidence" => 0.9,
          "handoff_prompt" => "Inspect the failed job.",
          "submitted_via" => "mcp_tool"
        }
      )
      Result.new(final_text: "{not json")
    end

    result = described_class.new(event: event, chat_session: chat_session, runner: runner).call

    expect(result).to include(
      "decision" => "act",
      "reason" => "tool submitted the decision",
      "submitted_via" => "mcp_tool"
    )
    expect(result.dig("context_clone", "source_message_count")).to eq(0)
    expect(event.reload).to be_evaluator_completed
  end

  it "retries malformed JSON once with a repair prompt before failing" do
    calls = []
    runner = lambda do |**kwargs|
      calls << kwargs.fetch(:prompt)
      if calls.one?
        Result.new(final_text: '{ "decision" "respond" }')
      else
        Result.new(final_text: JSON.generate(decision: "respond", reason: "fixed json", urgency: 0.4, confidence: 0.7))
      end
    end

    result = described_class.new(event: event, chat_session: chat_session, runner: runner).call

    expect(calls.size).to eq(2)
    expect(calls.second).to include("previous scoped event evaluator response was not usable")
    expect(result).to include("decision" => "respond", "reason" => "fixed json")
  end

  it "treats malformed low-severity informational events as no-op after the repair retry fails" do
    event.update!(
      source_kind: "insight_created",
      payload: { "kind" => "insight_created", "severity" => "info", "summary" => "Insight recorded" }
    )
    runner = lambda do |**_kwargs|
      Result.new(final_text: '{ "decision" "respond" }')
    end

    result = described_class.new(event: event, chat_session: chat_session, runner: runner).call

    expect(result).to include("decision" => "no_op", "submitted_via" => "low_severity_parse_fallback")
    expect(event.reload).to be_evaluator_completed
  end

  it "falls back to a low-confidence response for critical evaluator parse failures" do
    event.update!(payload: { "summary" => "Job failed", "severity" => "critical" })
    runner = lambda do |**_kwargs|
      Result.new(final_text: '{ "decision" "respond" }')
    end

    result = described_class.new(event: event, chat_session: chat_session, runner: runner).call

    expect(result).to include(
      "decision" => "respond",
      "confidence" => 0.0,
      "submitted_via" => "parse_failure_fallback"
    )
    expect(result.fetch("handoff_prompt")).to include("Evaluator parse error", "Job failed")
    expect(event.reload).to be_evaluator_completed
  end

  describe "evaluator MCP server config" do
    after { ChatMcpStdioFallback.reset_for_test! }

    let(:config) do
      allow(ChatProviders::Claude).to receive(:invoke_event_evaluator) do |mcp_config:, **|
        JSON.parse(File.read(mcp_config)).fetch("mcpServers").fetch("syrus-chat-evaluator-sidecar").symbolize_keys
      end
      ChatEventEvaluator::ProviderRunner.new.call(
        provider: "claude", chat_session:, event:, session_id: "evaluator-session-1",
        prompt: "Evaluate", transcript_jsonl: "", timeout: 60, max_turns: 1
      )
    end

    # Regression: this spawned bin/syrus-chat-sidecar, a Rails process, under
    # AgentSidecarEnvironment.build, which withholds the boot secrets because
    # the config file is agent-readable. It could not boot on any evaluator
    # run, and Muse fails a run outright when a required server fails to start.
    it "points the agent at the secret-free proxy rather than a Rails process" do
      expect(File.basename(config.fetch(:command))).to eq("syrus-mcp-proxy")
      expect(config.fetch(:args)).to eq([])
    end

    it "carries the proxy endpoint and no boot secrets" do
      env = config.fetch(:env)

      expect(env).to include("SYRUS_MCP_PROXY_URL", "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")
      expect(env.keys).not_to include(*AgentSidecarEnvironment::SECRET_ENV_KEYS)
    end

    it "mints a token that resolves to the evaluator tool surface" do
      env = config.fetch(:env)
      worker_id = ChatMcpStdioFallback.server.identity.fetch(:worker_id)

      resolved = McpInvocationContext.resolve(
        env.fetch("SYRUS_MCP_PROXY_INVOCATION_CONTEXT"), worker_id: worker_id
      )

      expect(resolved.tier).to eq("evaluator")
      expect(resolved.scoped_event_id).to eq(event.id)
      expect(resolved.evaluator_session_id).to eq("evaluator-session-1")
      # An evaluator run is scoped to an event, not a chat turn, so it must not
      # be rejected when the turn that triggered it has moved on.
      expect(resolved.current_message_id).to be_nil
    end

    it "falls back to the refusal responder when no daemon can be reached" do
      allow(ChatMcpTransportSelector).to receive(:select).and_raise(StandardError, "no daemon")
      allow(ChatMcpStdioFallback).to receive(:server).and_raise(StandardError, "no fallback")

      # Answering the handshake and declining every call beats a server that
      # cannot start: a required server failing startup kills the whole run.
      expect(File.basename(config.fetch(:command))).to eq("syrus-mcp-unavailable")
    end
  end
end
