require "rails_helper"
require_relative "../../support/claude_provider_fixtures"
require "tmpdir"

RSpec.describe ChatProviders::Claude do
  include ClaudeProviderFixtures

  let(:user) { Factories.user(claude_oauth_token: "oat-test", github_token: "ghp-test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let(:chat) { empty_claude_chat(user, repository: repository) }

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

  describe "plugin boundary" do
    it "implements the chat provider extension contract" do
      expect(described_class).to include(Syrus::Plugin::ChatProvider)
      expect(described_class.provider_key).to eq("claude")
      expect(described_class.provider).to eq("claude")
      expect(described_class.display_name).to eq("Claude")
      expect(described_class.available?).to eq(true)
    end
  end

  describe "#invoke" do
    it "preserves the current no-network Claude chat invocation contract" do
      Dir.mktmpdir("syrus-chat-contract") do |dir|
        workspace_path = File.join(dir, "workspace")
        mcp_config_path = File.join(dir, "syrus-chat-mcp-#{chat.id}-contract.json")
        FileUtils.mkdir_p(workspace_path)
        File.write(mcp_config_path, { mcpServers: { "syrus-chat-sidecar" => { type: "stdio" } } }.to_json)

        received = nil
        runner = ->(**kwargs) {
          received = kwargs
          result_fixture(session_id: "chat-session-1", transcript_jsonl: "{}\n")
        }
        streamed = []
        log_sink = ->(chunk = nil, **) { streamed << chunk }
        stop_requested = -> { false }
        process_started = ->(_process) { }
        adapter = described_class.new(
          chat: chat,
          runner: runner,
          image_paths: [ "/tmp/capture.png" ],
          file_paths: [ "/tmp/brief.pdf" ],
          env: { "GIT_TERMINAL_PROMPT" => "0" }
        )

        result = adapter.invoke(
          workspace_path: workspace_path,
          prompt: "What is the plan?",
          log_sink: log_sink,
          mcp_config: mcp_config_path,
          resume_session_id: "chat-session-0",
          stop_requested: stop_requested,
          process_started: process_started
        )

        expect(result.session_id).to eq("chat-session-1")
        expect(File.read(received[:mcp_config])).to eq(File.read(mcp_config_path))
        expect(received).to include(
          workspace_path: workspace_path,
          prompt: "What is the plan?",
          oauth_token: "oat-test",
          max_turns: nil,
          mcp_config: File.join(ChatWorkspace.agent_home_for(chat, "claude"), "mcp.json"),
          image_paths: [ "/tmp/capture.png" ],
          file_paths: [ "/tmp/brief.pdf" ],
          resume_session_id: "chat-session-0",
          disallowed_tools: a_collection_including(*%w[Write Edit MultiEdit NotebookEdit AskUserQuestion]),
          env: a_hash_including(
            "GIT_TERMINAL_PROMPT" => "0",
            "HOME" => ChatWorkspace.agent_home_for(chat, "claude").to_s
          ),
          stop_requested: stop_requested,
          process_started: process_started
        )
        received[:log_sink].call("visible stream chunk", kind: "assistant_text")
        expect(streamed).to include("visible stream chunk")
      end
    end

    it "allows Write/Edit/MultiEdit in Coding Mode when the feature flag is on" do
      Feature.find_or_create_by!(slug: "coding_mode") { |f| f.category = "Labs"; f.name = "Coding Mode" }
              .update!(enabled: true)
      chat.update!(mode: "coding")

      received = nil
      runner = ->(**kwargs) { received = kwargs; result_fixture }
      adapter = described_class.new(chat: chat, runner: runner)

      adapter.invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "Fix the bug.",
        log_sink: ->(*, **) { },
        mcp_config: "/tmp/mcp.json",
        resume_session_id: nil,
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(received[:disallowed_tools]).to include("NotebookEdit", "AskUserQuestion")
      expect(received[:disallowed_tools] & %w[Write Edit MultiEdit]).to be_empty
    end

    it "keeps Write/Edit disallowed in Coding Mode when the feature flag is off" do
      Feature.find_or_create_by!(slug: "coding_mode") { |f| f.category = "Labs"; f.name = "Coding Mode" }
              .update!(enabled: false)
      chat.update!(mode: "coding")

      received = nil
      runner = ->(**kwargs) { received = kwargs; result_fixture }
      adapter = described_class.new(chat: chat, runner: runner)

      adapter.invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "Fix the bug.",
        log_sink: ->(*, **) { },
        mcp_config: "/tmp/mcp.json",
        resume_session_id: nil,
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(received[:disallowed_tools]).to include(*%w[Write Edit MultiEdit NotebookEdit AskUserQuestion])
    end

    it "keeps Write/Edit disallowed in Planning Mode even when the coding_mode flag is on" do
      Feature.find_or_create_by!(slug: "coding_mode") { |f| f.category = "Labs"; f.name = "Coding Mode" }
              .update!(enabled: true)

      received = nil
      runner = ->(**kwargs) { received = kwargs; result_fixture }
      adapter = described_class.new(chat: chat, runner: runner)

      adapter.invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "What is the plan?",
        log_sink: ->(*, **) { },
        mcp_config: "/tmp/mcp.json",
        resume_session_id: nil,
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(received[:disallowed_tools]).to include(*%w[Write Edit MultiEdit NotebookEdit AskUserQuestion])
    end

    it "retries WITHOUT --resume when a resume hard-fails at startup (stale session)" do
      calls = []
      runner = ->(**kwargs) {
        calls << kwargs
        if kwargs[:resume_session_id]
          # `claude --resume <gone>` dies immediately: is_error, zero turns.
          result_fixture(is_error: true, outcome: "error_during_execution", turns: 0)
        else
          result_fixture(session_id: "fresh-session", turns: 2)
        end
      }
      adapter = described_class.new(chat: chat, runner: runner)

      result = adapter.invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "Continue.",
        log_sink: ->(*, **) { },
        mcp_config: "/tmp/mcp.json",
        resume_session_id: "gone-session",
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(calls.map { |call| call.fetch(:resume_session_id) }).to eq([ "gone-session", nil ])
      expect(result.session_id).to eq("fresh-session")
      # The fresh session has no prior context, so the retry must carry the FULL
      # chat system prompt (the resume-mode prompt omits it).
      expect(calls.first[:prompt]).not_to include("You are Syrus Chat")
      expect(calls.last[:prompt]).to include("You are Syrus Chat")
      expect(calls.last[:prompt]).to include("Continue.")
    end

    it "grounds the stale-resume fresh retry in a larger persisted transcript that keeps the first user message" do
      workspace = Dir.mktmpdir
      chat.messages.create!(role: "user", content: { "text" => "Original investigation request" })
      history = Array.new(30) { |index| "Historical answer #{index}" }
      history.each do |answer|
        chat.messages.create!(role: "assistant", content: { "text" => answer })
      end
      compact_fallback = ChatHistoryTranscriptRenderer.compact_fallback(
        chat_session: chat,
        current_message: chat.messages.last
      )

      calls = []
      runner = ->(**kwargs) {
        calls << kwargs
        if kwargs[:resume_session_id]
          result_fixture(is_error: true, outcome: "error_during_execution", turns: 0)
        else
          result_fixture(session_id: "fresh-session", turns: 2)
        end
      }
      adapter = described_class.new(chat: chat, runner: runner)

      adapter.invoke(
        workspace_path: workspace,
        prompt: [ "Resume-mode guidance", compact_fallback, "Continue from the current turn." ].join("\n\n---\n\n"),
        log_sink: ->(*, **) { },
        mcp_config: "/tmp/mcp.json",
        resume_session_id: "gone-session",
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      retry_prompt = calls.last.fetch(:prompt)
      expect(retry_prompt).to include("Persisted chat context recovered after provider resume failed:")
      expect(retry_prompt).not_to include("Recent persisted chat context fallback:")
      expect(retry_prompt).to include("user: Original investigation request")
      expect(retry_prompt.scan(/^assistant: (.*)$/).flatten).to eq(history)
    ensure
      FileUtils.rm_rf(workspace) if workspace
    end

    it "does NOT retry when the resumed turn runs (turns > 0) even if it errors" do
      calls = []
      runner = ->(**kwargs) {
        calls << kwargs
        result_fixture(is_error: true, outcome: "error_during_execution", turns: 3, session_id: "chat-session-0")
      }
      adapter = described_class.new(chat: chat, runner: runner)

      adapter.invoke(
        workspace_path: "/tmp/chat-workspace", prompt: "Continue.",
        log_sink: ->(*, **) { }, mcp_config: "/tmp/mcp.json",
        resume_session_id: "chat-session-0",
        stop_requested: -> { false }, process_started: ->(_process) { }
      )

      expect(calls.map { |call| call.fetch(:resume_session_id) }).to eq([ "chat-session-0" ])
    end

    it "swallows the stale-resume startup noise from the thread during the resume attempt" do
      seen = []
      runner = ->(**kwargs) {
        if kwargs[:resume_session_id]
          # The failing resume streams the scary line, then its zero-turn result.
          kwargs[:log_sink].call("No conversation found with session ID: gone-session", kind: "system")
          kwargs[:log_sink].call("[result] subtype=error_during_execution, is_error=true, turns=0, duration_ms=0", kind: "system")
          result_fixture(is_error: true, outcome: "error_during_execution", turns: 0)
        else
          result_fixture(session_id: "fresh-session", turns: 1)
        end
      }
      adapter = described_class.new(chat: chat, runner: runner)

      adapter.invoke(
        workspace_path: "/tmp/chat-workspace", prompt: "Continue.",
        log_sink: ->(chunk = nil, **) { seen << chunk },
        mcp_config: "/tmp/mcp.json", resume_session_id: "gone-session",
        stop_requested: -> { false }, process_started: ->(_process) { }
      )

      expect(seen).not_to include(a_string_matching(/No conversation found/))
      expect(seen).not_to include(a_string_matching(/turns=0/))
      expect(seen).to include(a_string_matching(/continuing from recent history/))
    end

    it "passes chat_model to the runner as model: when the session has one set" do
      chat.update!(chat_model: "claude-sonnet-4-6")

      received = nil
      runner = ->(**kwargs) { received = kwargs; result_fixture }
      adapter = described_class.new(chat: chat, runner: runner)

      adapter.invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "Hello.",
        log_sink: ->(*, **) { },
        mcp_config: "/tmp/mcp.json",
        resume_session_id: nil,
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(received[:model]).to eq("claude-sonnet-4-6")
    end

    it "passes nil as model: to the runner when no chat_model is set" do
      received = nil
      runner = ->(**kwargs) { received = kwargs; result_fixture }
      adapter = described_class.new(chat: chat, runner: runner)

      adapter.invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "Hello.",
        log_sink: ->(*, **) { },
        mcp_config: "/tmp/mcp.json",
        resume_session_id: nil,
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      expect(received[:model]).to be_nil
    end

    it "reports a chat_startup.session_restore phase when performance logging is enabled" do
      previous_threshold = ENV["SYRUS_PERFORMANCE_SLOW_PHASE_MS"]
      Dir.mktmpdir("syrus-chat-home") do |home|
        saved_home = ENV["HOME"]
        ENV["HOME"] = home
        workspace_path = Dir.mktmpdir("syrus-chat-workspace")
        chat.messages.create!(role: "user", content: { "text" => "hi" })
        Feature.find_or_create_by!(slug: "performance_logging") { |feature| feature.category = "Operations"; feature.name = "Performance logging" }
               .update!(enabled: true)
        ENV["SYRUS_PERFORMANCE_SLOW_PHASE_MS"] = "0"
        PerformanceLogging::Store.clear!

        runner = ->(**kwargs) { result_fixture(session_id: "chat-session-1") }
        adapter = described_class.new(chat: chat, runner: runner)

        adapter.invoke(
          workspace_path: workspace_path,
          prompt: "What is the plan?",
          log_sink: ->(*, **) { },
          mcp_config: "/tmp/mcp.json",
          resume_session_id: "chat-session-0",
          stop_requested: -> { false },
          process_started: ->(_process) { }
        )

        event = PerformanceLogging::Store.recent.find { |e| e["phase"] == "chat_startup.session_restore" }
        expect(event["metadata"]).to include("chat_session_id" => chat.id.to_s)
      ensure
        ENV["SYRUS_PERFORMANCE_SLOW_PHASE_MS"] = previous_threshold
        ENV["HOME"] = saved_home
        PerformanceLogging::Store.clear!
        FileUtils.rm_rf(workspace_path) if workspace_path
      end
    end
  end

  describe "#session_capture" do
    it "captures raw Claude JSONL and normalized replay messages" do
      jsonl = [
        { "type" => "user", "message" => { "content" => "Hello" } },
        { "type" => "assistant", "message" => { "content" => [
          { "type" => "text", "text" => "Hi there" },
          { "type" => "tool_use", "name" => "repo_info", "input" => { "slug" => "acme/widgets" }, "id" => "toolu_1" }
        ] } },
        { "type" => "user", "message" => { "content" => [
          { "type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "ok", "is_error" => false }
        ] } }
      ].map(&:to_json).join("\n")

      capture = described_class.new(chat: chat).session_capture(
        result_fixture(session_id: "chat-session-1", transcript_jsonl: "#{jsonl}\n")
      )

      expect(capture).to have_attributes(
        provider: "claude",
        session_id: "chat-session-1",
        transcript_jsonl: "#{jsonl}\n",
        missing_message: nil
      )
      expect(capture.normalized_messages).to include(
        { "role" => "user", "content" => "Hello" },
        { "role" => "assistant", "content" => "Hi there" },
        { "role" => "tool_use", "content" => include(name: "repo_info", id: "toolu_1") },
        { "role" => "tool_result", "content" => include(tool_use_id: "toolu_1", error: false) }
      )
    end

    it "reads Claude's canonical JSONL path when the invocation result omits transcript data" do
      Dir.mktmpdir("syrus-chat-home") do |home|
        saved_home = ENV["HOME"]
        ENV["HOME"] = home
        workspace_path = Pathname.new(Dir.mktmpdir("syrus-chat-workspace"))
        chat.update!(workspace_path: workspace_path.to_s)
        path = ProviderSession.canonical_path_for(
          home: home,
          cwd: workspace_path,
          session_id: "chat-session-1"
        )
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "{\"type\":\"system\"}\n")

        capture = described_class.new(chat: chat).session_capture(result_fixture(session_id: "chat-session-1"))

        expect(capture.transcript_jsonl).to eq("{\"type\":\"system\"}\n")
      ensure
        ENV["HOME"] = saved_home
        FileUtils.rm_rf(workspace_path) if workspace_path
      end
    end

    it "merges sibling subagent transcripts into normalized_messages, tagging nested calls with sidechain + parent_tool_use_id" do
      Dir.mktmpdir("syrus-chat-home") do |home|
        saved_home = ENV["HOME"]
        ENV["HOME"] = home
        workspace_path = Pathname.new(Dir.mktmpdir("syrus-chat-workspace"))
        chat.update!(workspace_path: workspace_path.to_s)
        session_id = "chat-session-1"
        path = ProviderSession.canonical_path_for(home: home, cwd: workspace_path, session_id: session_id)
        FileUtils.mkdir_p(File.dirname(path))

        main_jsonl = [
          { "type" => "assistant", "timestamp" => "2026-08-18T00:00:00Z", "message" => { "content" => [
            { "type" => "tool_use", "name" => "Agent", "input" => {}, "id" => "toolu_agent1" }
          ] } },
          { "type" => "user", "timestamp" => "2026-08-18T00:00:05Z", "message" => { "content" => [
            { "type" => "tool_result", "tool_use_id" => "toolu_agent1", "content" => "done" }
          ] } }
        ].map(&:to_json).join("\n")
        File.write(path, "#{main_jsonl}\n")

        subagents_dir = ProviderSession.canonical_subagents_dir_for(home: home, cwd: workspace_path, session_id: session_id)
        FileUtils.mkdir_p(subagents_dir)
        File.write(File.join(subagents_dir, "agent-a1.meta.json"), { "toolUseId" => "toolu_agent1" }.to_json)
        File.write(File.join(subagents_dir, "agent-a1.jsonl"), [
          { "type" => "assistant", "isSidechain" => true, "timestamp" => "2026-08-18T00:00:02Z", "message" => { "content" => [
            { "type" => "tool_use", "name" => "Read", "input" => { "file_path" => "/foo" }, "id" => "sub1" }
          ] } },
          { "type" => "user", "isSidechain" => true, "timestamp" => "2026-08-18T00:00:03Z", "message" => { "content" => [
            { "type" => "tool_result", "tool_use_id" => "sub1", "content" => "file contents" }
          ] } }
        ].map(&:to_json).join("\n"))

        capture = described_class.new(chat: chat).session_capture(result_fixture(session_id: session_id))

        # The raw capture stays exactly what's on disk for the main session --
        # subagent files are merged only for the normalized replay messages.
        expect(capture.transcript_jsonl).to eq("#{main_jsonl}\n")

        expect(capture.normalized_messages).to include(
          { "role" => "tool_use", "content" => include(name: "Agent", id: "toolu_agent1") },
          { "role" => "tool_use", "content" => include(name: "Read", id: "sub1"),
            "sidechain" => true, "parent_tool_use_id" => "toolu_agent1" },
          { "role" => "tool_result", "content" => include(tool_use_id: "sub1", content: "file contents"),
            "sidechain" => true, "parent_tool_use_id" => "toolu_agent1" }
        )
      ensure
        ENV["HOME"] = saved_home
        FileUtils.rm_rf(workspace_path) if workspace_path
      end
    end

    it "does not read a transcript path for an unsafe session id" do
      capture = with_outside_transcript(ChatWorkspace.path_for(chat)) do
        described_class.new(chat: chat).session_capture(result_fixture(session_id: "../outside"))
      end

      expect(capture.provider).to eq("claude")
      expect(capture.session_id).to eq("../outside")
      expect(capture.transcript_jsonl).to be_nil
      expect(capture.normalized_messages).to eq([])
      expect(capture.missing_message).to be_present
    end
  end
end
