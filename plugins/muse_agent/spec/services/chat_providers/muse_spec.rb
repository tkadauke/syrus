require "rails_helper"
require_relative "../../support/muse_spec_support"
require "tmpdir"

RSpec.describe ChatProviders::Muse do
  include MuseSpecSupport
  include_context "isolated Muse workspace"

  before do
    muse_plugin.update!(enabled: true)
  end

  let(:user) { Factories.user(muse_api_key: "muse-secret", github_token: "ghp-test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let(:chat) { ChatSessions::Creator.new(repository:, user:, provider: "muse", prompt: "Hello").call.chat_session }

  let(:home) { ChatWorkspace.agent_home_for(chat, "muse").to_s }

  def capture_chat_exec(final_text: "done")
    captured = {}
    stub_muse_processes do |request|
      raise "Chat must use the exec transcript" if request[:command].second == "export"

      captured.merge!(request)
      captured[:prompt] = File.read(flag_value(request[:command], "--prompt-file"))
      payload = { outcome: "success", turns: 1, final_text: }
      request[:on_output_line].call({ record_type: "event", payload_type: "run.terminal.completed", payload: }.to_json)
      process_result
    end
    captured
  end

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
      adapter = described_class.new(chat:)
      elapsed = 0
      allow(Process).to receive(:clock_gettime).and_wrap_original do |original, clock, *args|
        now = original.call(clock, *args)
        clock == Process::CLOCK_MONOTONIC && args.empty? ? now + elapsed : now
      end
      allow(adapter).to receive(:sleep) { |seconds| elapsed += seconds }
      live_muse_process(chat:, session_id: "muse-thread-1")

      stub_muse_processes { raise "A held session must not launch Muse" }
      result = adapter.invoke(
        workspace_path: muse_workspace,
        prompt: "Do not lose this message",
        log_sink: ->(*, **) { },
        mcp_config: "/unused",
        resume_session_id: "muse-thread-1",
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(elapsed).to be_positive
      expect(result.outcome).to eq("muse_session_held")
      expect(result).to have_attributes(turns: 0, session_id: "muse-thread-1", final_text: be_present)
      expect(result).not_to be_success
    end

    it "preserves required and optional chat MCP tiers for a fresh chat" do
      check_chat_tiers(resume_session_id: nil)
    end

    it "preserves the chat home and both MCP tiers when resuming a session" do
      check_chat_tiers(resume_session_id: "muse-thread-1")
    end

    def check_chat_tiers(resume_session_id:)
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

      request = capture_chat_exec
      described_class.new(chat: chat).invoke(
        workspace_path: muse_workspace,
        prompt: "What is the plan?",
        log_sink: ->(*, **) { },
        mcp_config: mcp_config.path,
        resume_session_id:,
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(flag_value(request[:command], "--workspace")).to eq(muse_workspace)
      expect(flag_value(request[:command], "--session-id")).to eq(resume_session_id) if resume_session_id
      expect(request[:stdin_data]).to eq("muse-secret")
      expect(request[:env]).to include("HOME" => home)
      expect(muse_servers(home)).to include(
        "syrus-chat-sidecar" => include(
          "command" => "/app/bin/syrus-chat-sidecar", "args" => [ "--tier", "essential" ],
          "env" => include("SYRUS_CHAT_SESSION_ID" => chat.id.to_s), "mode" => "required"
        ),
        "syrus-chat-deferred-sidecar" => include(
          "command" => "/app/bin/syrus-chat-sidecar", "args" => [ "--tier", "deferred" ],
          "env" => include("SYRUS_CHAT_MCP_TOOL_TIER" => "deferred"), "mode" => "optional"
        )
      )
    ensure
      mcp_config&.close!
    end

    it "passes the resumed chat, callbacks, model, and effort to the runner" do
      chat.update!(chat_model: "muse-spark-test", chat_effort: "high")
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({ mcpServers: {} }.to_json)
      mcp_config.flush

      started = []
      stop_requested = -> { true }
      process_started = ->(process) { started << process }
      invocation_kwargs = nil
      invocation_result = result_fixture(session_id: "muse-thread-1", transcript_jsonl: "{\"type\":\"event\"}\n")
      runner = lambda do |**options|
        invocation_kwargs = options
        options.fetch(:process_started).call(:muse)
        invocation_result
      end

      result = described_class.new(chat: chat, runner:).invoke(
        workspace_path: muse_workspace,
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
        workspace_path: muse_workspace,
        session_id: "muse-thread-1",
        model: "muse-spark-test",
        reasoning_effort: "high",
        transcript_policy: :exec_jsonl
      )
      expect(started).to include(:muse)
      expect(invocation_kwargs.fetch(:stop_requested).call).to be true
    ensure
      mcp_config&.close!
    end

    it "keeps the resume session when only the failure text mentions a missing session" do
      responses = [
        { turns: 0, is_error: true, outcome: "run_failed", final_text: "Muse session not found expired" },
        { outcome: "success" }
      ].each
      runner = ->(session_id:, **) { result_fixture(session_id:, **responses.next) }
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({ mcpServers: { "syrus-chat-sidecar" => { command: "/app/bin/syrus-chat-sidecar" } } }.to_json)
      mcp_config.flush

      result = described_class.new(chat:, runner:).invoke(
        workspace_path: muse_workspace, prompt: "Continue.", log_sink: ->(*, **) { },
        mcp_config: mcp_config.path, resume_session_id: "s1",
        stop_requested: -> { false }, process_started: ->(_p) { }
      )

      expect(result).to have_attributes(outcome: "run_failed", session_id: "s1")
    ensure
      mcp_config&.close!
    end

    it "retries as a fresh Muse session when resume fails before any turn runs" do
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({ mcpServers: { "syrus-chat-sidecar" => { command: "/app/bin/syrus-chat-sidecar" } } }.to_json)
      mcp_config.flush
      calls = []
      runner = lambda do |session_id:, prompt:, **|
        calls << { session_id:, prompt: }
        if session_id == "stale-session"
          result_fixture(session_id:, turns: 0, is_error: true, outcome: "session_not_found")
        else
          result_fixture(session_id:)
        end
      end
      seen = []

      result = described_class.new(chat:, runner:).invoke(
        workspace_path: muse_workspace,
        prompt: "Continue.",
        log_sink: ->(chunk = nil, **) { seen << chunk },
        mcp_config: mcp_config.path,
        resume_session_id: "stale-session",
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(calls.first[:session_id]).to eq("stale-session")
      expect(result).to be_success
      expect(result.session_id).to be_present
      expect(result.session_id).not_to eq("stale-session")
      expect(calls.last[:session_id]).to eq(result.session_id)
      expect(calls.last[:prompt]).to include("You are Syrus Chat", repository.slug, "Continue.")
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

      request = capture_chat_exec(final_text: { decision: "no_op" }.to_json)

      result = described_class.invoke_event_evaluator(
        chat_session: chat,
        workspace_path: muse_workspace,
        prompt: "Evaluate this event.",
        session_id: "muse-evaluator-session",
        transcript_jsonl: "{\"type\":\"event\"}\n",
        mcp_config: mcp_config.path,
        timeout: 30,
        max_turns: 2,
        runner: nil
      )

      expect(JSON.parse(result.final_text)).to include("decision" => "no_op")
      expect(request).to include(prompt: "Evaluate this event.", stdin_data: "muse-secret", timeout: 30)
      expect(request[:env]).to include("HOME" => home)
      expect(flag_value(request[:command], "--workspace")).to eq(muse_workspace)
      expect(flag_value(request[:command], "--session-id")).to eq("muse-evaluator-session")
      expect(flag_value(request[:command], "--max-model-steps")).to eq("2")
      expect(muse_servers(home)).to include(
        "syrus-chat-evaluator-sidecar" => include("mode" => "required"),
        "syrus-chat-deferred-sidecar" => include("mode" => "optional")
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
      runner = lambda do |**options|
        invocation_kwargs = options
        result_fixture(session_id: options[:session_id])
      end

      described_class.invoke_event_evaluator(
        chat_session: chat,
        workspace_path: muse_workspace,
        prompt: "Evaluate this event.",
        session_id: "muse-evaluator-session",
        transcript_jsonl: transcript,
        mcp_config: mcp_config.path,
        timeout: 30,
        max_turns: 2,
        runner: runner
      )

      expect(invocation_kwargs[:prompt]).to include("user: recent context", "Evaluate this event.")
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
            command: "/app/bin/syrus-chat-sidecar",
            url: "http://127.0.0.1:4805/mcp",
            headers: { "X-Syrus-Invocation-Context" => "token" }
          }
        }
      }.to_json)
      mcp_config.flush

      expect { described_class.mcp_server_for(mcp_config.path) }
        .to raise_error(ArgumentError)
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
        .to raise_error(ArgumentError)
    ensure
      mcp_config&.close!
    end
  end

  it "launches chat with the shared headless workspace flags" do
    request = capture_chat_exec
    Tempfile.create([ "chat-mcp", ".json" ]) do |config|
      config.write({ mcpServers: {} }.to_json)
      config.flush
      described_class.new(chat:).invoke(
        workspace_path: muse_workspace, prompt: "Hello", log_sink: ->(*, **) { },
        mcp_config: config.path, resume_session_id: nil,
        stop_requested: -> { false }, process_started: ->(_process) { }
      )
    end

    command = request.fetch(:command)
    expect(command.first(2)).to eq(%w[muse exec])
    expect(command).to include("--trust-workspace", "--disable-approval", "--disable-sandbox", "--user-input-auto-resolve")
    expect(flag_value(command, "--approval-mode")).to eq("never")
    expect(command).not_to include("--yolo")
  end
end
