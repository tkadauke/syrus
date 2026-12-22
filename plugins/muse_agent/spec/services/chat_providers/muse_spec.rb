require "rails_helper"
require "tmpdir"

RSpec.describe ChatProviders::Muse do
  before do
    PluginRecord.find_or_create_by!(name: "muse_agent").update!(enabled: true, default_enabled: false, disableable: true)
  end

  let(:user) { Factories.user(muse_api_key: "muse-secret", github_token: "ghp-test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let(:chat) { ChatSession.create!(repository: repository, user: user, chat_provider: "muse") }

  def result_fixture(**overrides)
    AgentInvocation::Result.new(**{
      turns: 1,
      exit_status: 0,
      timed_out: false,
      is_error: false,
      outcome: "success",
      final_text: nil,
      session_id: nil
    }.merge(overrides))
  end

  around do |example|
    old_data_root = ENV["SYRUS_DATA_ROOT"]
    data_root = Dir.mktmpdir("syrus-muse-chat-provider")
    ENV["SYRUS_DATA_ROOT"] = data_root
    example.run
  ensure
    ENV["SYRUS_DATA_ROOT"] = old_data_root
    FileUtils.rm_rf(data_root) if data_root
  end

  describe "plugin boundary" do
    it "implements the chat provider extension contract" do
      expect(described_class).to include(Syrus::Plugin::ChatProvider)
      expect(described_class.provider_key).to eq("muse")
      expect(described_class.provider).to eq("muse")
      expect(described_class.display_name).to eq("Muse Code")
      expect(described_class.available?).to eq(true)
    end
  end

  describe "#invoke" do
    it "waits for a live Muse process and returns a distinct failure while it still holds the session" do
      stub_const("ChatProviders::Muse::HELD_SESSION_WAIT_SECONDS", 0.01)
      stub_const("ChatProviders::Muse::HELD_SESSION_POLL_SECONDS", 0.001)
      SpawnedProcess.create!(
        kind: "agent",
        command: "muse exec --session-id muse-thread-1",
        hostname: "worker-1",
        pid: 123,
        started_at: Time.current,
        chat_session: chat
      )

      expect(MuseInvocation).not_to receive(:new)
      result = described_class.new(chat: chat).invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "Do not lose this message",
        log_sink: ->(*, **) { },
        mcp_config: "/unused",
        resume_session_id: "muse-thread-1",
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(result.outcome).to eq("muse_session_held")
      expect(result.final_text).to include("still running", "message was not sent")
      expect(result).not_to be_success
    end

    it "preserves required and optional chat MCP tiers when building the Muse invocation" do
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({
        mcpServers: {
          "syrus-chat-sidecar" => {
            type: "stdio",
            command: "/app/bin/syrus-chat-sidecar",
            args: [ "--tier", "essential" ],
            env: { "SYRUS_CHAT_SESSION_ID" => chat.id.to_s },
            alwaysLoad: true
          },
          "syrus-chat-deferred-sidecar" => {
            type: "stdio",
            command: "/app/bin/syrus-chat-sidecar",
            args: [ "--tier", "deferred" ],
            env: { "SYRUS_CHAT_MCP_TOOL_TIER" => "deferred" },
            alwaysLoad: false
          }
        }
      }.to_json)
      mcp_config.flush

      invocation_kwargs = nil
      expect(MuseInvocation).to receive(:new) do |_workspace_path, **kwargs|
        invocation_kwargs = kwargs
        instance_double(MuseInvocation, run: result_fixture(session_id: "muse-thread-1"))
      end

      described_class.new(chat: chat).invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "What is the plan?",
        log_sink: ->(*, **) { },
        mcp_config: mcp_config.path,
        resume_session_id: nil,
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(invocation_kwargs[:api_key]).to eq("muse-secret")
      expect(invocation_kwargs[:mcp_server]).to match(
        "syrus-chat-sidecar" => include(required: true),
        "syrus-chat-deferred-sidecar" => include(required: false)
      )
    ensure
      mcp_config&.close!
    end

    it "invokes Muse with chat MCP servers, chat Muse home, callbacks, model, and effort" do
      chat.update!(chat_model: "muse-spark-test", chat_effort: "high")
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({
        mcpServers: {
          "syrus-chat-sidecar" => {
            type: "stdio",
            command: "/app/bin/syrus-chat-sidecar",
            args: [ "--tier", "essential" ],
            env: { "SYRUS_CHAT_SESSION_ID" => chat.id.to_s },
            alwaysLoad: true
          },
          "syrus-chat-deferred-sidecar" => {
            type: "stdio",
            command: "/app/bin/syrus-chat-sidecar",
            args: [ "--tier", "deferred" ],
            env: { "SYRUS_CHAT_MCP_TOOL_TIER" => "deferred" },
            alwaysLoad: false
          }
        }
      }.to_json)
      mcp_config.flush

      stop_requested = -> { false }
      process_started = ->(_process) { }
      invocation_kwargs = nil
      invocation_result = result_fixture(session_id: "muse-thread-1", transcript_jsonl: "{\"type\":\"event\"}\n")
      expect(MuseInvocation).to receive(:new) do |workspace_path, **kwargs|
        expect(workspace_path).to eq("/tmp/chat-workspace")
        invocation_kwargs = kwargs
        instance_double(MuseInvocation, run: invocation_result)
      end

      result = described_class.new(chat: chat, runner: ->(**_kwargs) { raise "runner should be passed through, not called directly" }).invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "What is the plan?",
        log_sink: ->(*, **) { },
        mcp_config: mcp_config.path,
        resume_session_id: "muse-thread-1",
        stop_requested: stop_requested,
        process_started: process_started
      )

      expect(result.session_id).to eq("muse-thread-1")
      expect(invocation_kwargs).to include(
        prompt: "What is the plan?",
        api_key: "muse-secret",
        runner: be_present,
        session_id: "muse-thread-1",
        model: "muse-spark-test",
        reasoning_effort: "high",
        transcript_policy: :exec_jsonl,
        muse_home: ChatWorkspace.agent_home_for(chat, "muse"),
        stop_requested: stop_requested,
        process_started: process_started
      )
      expect(invocation_kwargs[:mcp_server]).to eq(
        "syrus-chat-sidecar" => {
          command: "/app/bin/syrus-chat-sidecar",
          args: [ "--tier", "essential" ],
          env: { "SYRUS_CHAT_SESSION_ID" => chat.id.to_s },
          required: true
        },
        "syrus-chat-deferred-sidecar" => {
          command: "/app/bin/syrus-chat-sidecar",
          args: [ "--tier", "deferred" ],
          env: { "SYRUS_CHAT_MCP_TOOL_TIER" => "deferred" },
          required: false
        }
      )
    ensure
      mcp_config&.close!
    end

    it "keeps the resume session when only the failure text mentions a missing session" do
      calls = []
      allow(MuseInvocation).to receive(:new) do |_path, **kwargs|
        calls << kwargs
        instance_double(MuseInvocation, run: result_fixture(
          session_id: kwargs[:session_id], turns: 0, is_error: true,
          outcome: "run_failed", final_text: "Muse session not found expired"
        ))
      end
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({ mcpServers: { "syrus-chat-sidecar" => { command: "/app/bin/syrus-chat-sidecar" } } }.to_json)
      mcp_config.flush

      described_class.new(chat: chat).invoke(
        workspace_path: "/tmp/chat-workspace", prompt: "Continue.", log_sink: ->(*, **) { },
        mcp_config: mcp_config.path, resume_session_id: "s1",
        stop_requested: -> { false }, process_started: ->(_p) { }
      )

      expect(calls.size).to eq(1)
    ensure
      mcp_config&.close!
    end

    it "retries as a fresh Muse session when resume fails before any turn runs" do
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({ mcpServers: { "syrus-chat-sidecar" => { command: "/app/bin/syrus-chat-sidecar" } } }.to_json)
      mcp_config.flush
      calls = []
      allow(MuseInvocation).to receive(:new) do |workspace_path, **kwargs|
        calls << [ workspace_path, kwargs ]
        result = if kwargs[:session_id].present?
          result_fixture(
            session_id: kwargs[:session_id],
            turns: 0,
            is_error: true,
            outcome: "session_not_found",
            final_text: "Muse session not found"
          )
        else
          result_fixture(session_id: "fresh-muse-session", turns: 1)
        end
        instance_double(MuseInvocation, run: result)
      end
      seen = []

      result = described_class.new(chat: chat).invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "Continue.",
        log_sink: ->(chunk = nil, **) { seen << chunk },
        mcp_config: mcp_config.path,
        resume_session_id: "stale-session",
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(result.session_id).to eq("fresh-muse-session")
      expect(calls.size).to eq(2)
      expect(calls.first.second[:session_id]).to eq("stale-session")
      expect(calls.second.second[:session_id]).to be_nil
      expect(calls.second.second[:prompt]).to include("You are Syrus Chat", "Continue.")
      expect(seen).to include(a_string_matching(/continuing from recent history/))
    ensure
      mcp_config&.close!
    end
  end

  describe ".invoke_event_evaluator" do
    it "supports scoped evaluator calls through the Muse adapter" do
      mcp_config = Tempfile.new([ "syrus-chat-evaluator-mcp", ".json" ])
      mcp_config.write({
        mcpServers: {
          "syrus-chat-evaluator-sidecar" => {
            type: "stdio",
            command: "/app/bin/syrus-chat-sidecar",
            args: [ "--tier", "evaluator" ],
            env: { "SYRUS_CHAT_SESSION_ID" => chat.id.to_s },
            alwaysLoad: true
          },
          "syrus-chat-deferred-sidecar" => {
            type: "stdio",
            command: "/app/bin/syrus-chat-sidecar",
            args: [ "--tier", "deferred" ],
            env: { "SYRUS_CHAT_MCP_TOOL_TIER" => "deferred" },
            alwaysLoad: false
          }
        }
      }.to_json)
      mcp_config.flush

      invocation_kwargs = nil
      invocation_result = result_fixture(session_id: "muse-evaluator-session", final_text: "{\"decision\":\"no_op\"}")
      runner = ->(**_kwargs) { raise "runner should be passed through, not called directly" }
      expect(MuseInvocation).to receive(:new) do |workspace_path, **kwargs|
        expect(workspace_path).to eq("/tmp/evaluator-workspace")
        invocation_kwargs = kwargs
        instance_double(MuseInvocation, run: invocation_result)
      end

      result = described_class.invoke_event_evaluator(
        chat_session: chat,
        workspace_path: "/tmp/evaluator-workspace",
        prompt: "Evaluate this event.",
        session_id: "muse-evaluator-session",
        transcript_jsonl: "{\"type\":\"event\"}\n",
        mcp_config: mcp_config.path,
        timeout: 30,
        max_turns: 2,
        runner: runner
      )

      expect(result.final_text).to include("no_op")
      expect(invocation_kwargs).to include(
        prompt: "Evaluate this event.",
        api_key: "muse-secret",
        runner: runner,
        timeout: 30,
        session_id: "muse-evaluator-session",
        max_model_steps: 2,
        transcript_policy: :exec_jsonl,
        muse_home: ChatWorkspace.agent_home_for(chat, "muse")
      )
      expect(invocation_kwargs[:mcp_server]).to include("syrus-chat-evaluator-sidecar")
      expect(invocation_kwargs[:mcp_server]).to include(
        "syrus-chat-evaluator-sidecar" => include(required: true),
        "syrus-chat-deferred-sidecar" => include(required: false)
      )
    ensure
      mcp_config&.close!
    end

    it "includes the disposable transcript clone in the evaluator prompt" do
      transcript = ChatSessionRehydrator::Muse.new(
        chat,
        session_id: "muse-evaluator-session",
        messages: [
          ChatEventEvaluator::MessageSnapshot.new(
            id: 1,
            role: "user",
            content: { "text" => "recent context" },
            created_at: Time.current,
            tool_name: nil,
            tool_use_id: nil
          )
        ]
      ).call
      mcp_config = Tempfile.new([ "syrus-chat-evaluator-mcp", ".json" ])
      mcp_config.write({ mcpServers: { "syrus-chat-evaluator-sidecar" => { command: "/app/bin/syrus-chat-sidecar" } } }.to_json)
      mcp_config.flush

      invocation_kwargs = nil
      expect(MuseInvocation).to receive(:new) do |_workspace_path, **kwargs|
        invocation_kwargs = kwargs
        instance_double(MuseInvocation, run: result_fixture(session_id: "muse-evaluator-session"))
      end

      described_class.invoke_event_evaluator(
        chat_session: chat,
        workspace_path: "/tmp/evaluator-workspace",
        prompt: "Evaluate this event.",
        session_id: "muse-evaluator-session",
        transcript_jsonl: transcript,
        mcp_config: mcp_config.path,
        timeout: 30,
        max_turns: 2,
        runner: ->(**_kwargs) { }
      )

      expect(invocation_kwargs[:prompt]).to include("user: recent context")
    ensure
      mcp_config&.close!
    end
  end

  describe "#credentials_missing?" do
    it "reports missing Muse credentials" do
      user.update!(muse_api_key: nil)

      adapter = described_class.new(chat: chat)

      expect(adapter.credentials_missing?).to eq(true)
      expect(adapter.credentials_missing_message).to include("Muse credentials are missing")
    end
  end

  describe ".mcp_server_for" do
    it "rejects non-stdio MCP server entries with an explicit configuration error" do
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({
        mcpServers: {
          "syrus-chat-sidecar" => {
            type: "http",
            url: "http://127.0.0.1:4805/mcp",
            headers: { "X-Syrus-Invocation-Context" => "token" }
          }
        }
      }.to_json)
      mcp_config.flush

      expect { described_class.mcp_server_for(mcp_config.path) }
        .to raise_error(ArgumentError, /syrus-chat-sidecar.*http.*stdio/)
    ensure
      mcp_config&.close!
    end

    it "rejects stdio MCP server entries that omit the command" do
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({
        mcpServers: {
          "syrus-chat-sidecar" => {
            type: "stdio",
            args: [ "--tier", "essential" ]
          }
        }
      }.to_json)
      mcp_config.flush

      expect { described_class.mcp_server_for(mcp_config.path) }
        .to raise_error(ArgumentError, /syrus-chat-sidecar.*missing a stdio command/)
    ensure
      mcp_config&.close!
    end
  end

  # Chat gets --trust-workspace (and every other exec flag) only because it
  # builds its command through MuseInvocation rather than assembling its own.
  # A chat path that shelled out to `muse exec` directly would quietly go back
  # to running without the workspace's rules and skills, and would look fine.
  it "builds its muse command through MuseInvocation, not its own argv" do
    source = File.read(
      Rails.root.join("plugins/muse_agent/app/services/chat_providers/muse.rb")
    )

    expect(source).to include("MuseInvocation.new")
    expect(source).not_to match(/"muse",\s*"exec"/),
      "chat must not assemble its own muse exec command -- it would miss shared flags"
  end
end
