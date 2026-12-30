require "rails_helper"
require "tmpdir"

RSpec.describe ChatProviders::Codex do
  let(:user) { Factories.user(codex_api_key: "sk-test", github_token: "ghp-test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let(:chat) { ChatSessions::Creator.new(repository: repository, user: user, provider: "codex", prompt: "Start").call.chat_session }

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

  around do |ex|
    old_data_root = ENV["SYRUS_DATA_ROOT"]
    data_root = Dir.mktmpdir("syrus-codex-chat-provider")
    ENV["SYRUS_DATA_ROOT"] = data_root
    ex.run
  ensure
    ENV["SYRUS_DATA_ROOT"] = old_data_root
    FileUtils.rm_rf(data_root) if data_root
  end

  describe "plugin boundary" do
    it "implements the chat provider extension contract" do
      expect(described_class).to include(Syrus::Plugin::ChatProvider)
      expect(described_class.provider_key).to eq("codex")
      expect(described_class.provider).to eq("codex")
      expect(described_class.display_name).to eq("Codex")
      expect(described_class.available?).to eq(true)
    end
  end

  describe "#invoke" do
    it "invokes Codex with chat MCP servers, chat Codex home, resume transcript, and callbacks without live auth" do
      chat.create_provider_session!(
        provider: "codex",
        session_id: "codex-thread-1",
        transcript_jsonl: "{\"type\":\"raw_rollout_with_stale_mcp_token\"}\n"
      )
      chat.messages.create!(
        role: "assistant",
        content: [
          { "type" => "text", "text" => "Previous answer." }
        ]
      )
      account = user.default_provider_account("codex")
      account.update!(credential_payload: account.credential_payload.merge("codex_api_key" => "sk-account"))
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

      received = nil
      allow(Rails.logger).to receive(:info).and_call_original
      runner = ->(**kwargs) {
        received = kwargs
        result_fixture(session_id: "codex-thread-2", transcript_jsonl: "{\"type\":\"turn\"}\n")
      }
      log_sink = ->(*, **) { }
      stop_requested = -> { false }
      process_started = ->(_process) { }

      result = described_class.new(chat: chat, runner: runner).invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "What is the plan?",
        log_sink: log_sink,
        mcp_config: mcp_config.path,
        resume_session_id: "codex-thread-1",
        stop_requested: stop_requested,
        process_started: process_started
      )

      expect(result.session_id).to eq("codex-thread-2")
      expect(received).to include(
        workspace_path: "/tmp/chat-workspace",
        prompt: "What is the plan?",
        api_key: "sk-account",
        log_sink: log_sink,
        codex_home: ChatWorkspace.agent_home_for(chat, "codex").to_s,
        resume_session_id: "codex-thread-1",
        stop_requested: stop_requested,
        process_started: process_started
      )
      expect(received[:resume_transcript_jsonl]).to include("Previous answer.")
      expect(received[:resume_transcript_jsonl]).not_to include("raw_rollout_with_stale_mcp_token")
      expect(received[:mcp_servers]).to include(
        "syrus-chat-sidecar" => include(
          command: "/app/bin/syrus-chat-sidecar",
          args: [ "--tier", "essential" ],
          env: { "SYRUS_CHAT_SESSION_ID" => chat.id.to_s },
          required: true
        ),
        "syrus-chat-deferred-sidecar" => include(
          command: "/app/bin/syrus-chat-sidecar",
          args: [ "--tier", "deferred" ],
          env: { "SYRUS_CHAT_MCP_TOOL_TIER" => "deferred" },
          required: false
        )
      )
      %w[auth_refresh_lock auth_prepare auth_persist].each do |stage|
        expect(Rails.logger).to have_received(:info).with(a_string_including("[codex startup]", %(stage="#{stage}"))).at_least(:once)
      end
      expect(user.reload.codex_usage_observed_at).to be_nil
      expect(a_request(:get, CodexUsageProbe::CHATGPT_USAGE_URL)).not_to have_been_made
    ensure
      mcp_config&.close!
    end

    it "persists a ChatGPT token refreshed by the chat runner" do
      user.update!(codex_auth_mode: "chatgpt_login", codex_auth_json: Factories.codex_auth_json)
      account = user.default_provider_account("codex")
      stub_request(:get, CodexUsageProbe::CHATGPT_USAGE_URL).to_return(status: 429)
      runner = ->(codex_home:, **) {
        File.write(File.join(codex_home, "auth.json"), Factories.codex_auth_json(access_token: "chat-refresh"))
        result_fixture
      }

      Tempfile.create("chat-mcp") do |config|
        config.write({ mcpServers: {} }.to_json)
        config.flush
        described_class.new(chat: chat, runner: runner).invoke(
          workspace_path: Dir.tmpdir, prompt: "Hello", log_sink: ->(*, **) { }, mcp_config: config.path,
          resume_session_id: nil, stop_requested: -> { false }, process_started: ->(_) { }
        )
      end

      expect(JSON.parse(account.reload.credential(:codex_auth_json)).dig("tokens", "access_token")).to eq("chat-refresh")
    end

    it "bypasses the cached full transcript for compacted chats" do
      # Compaction is disabled for all chats. Enable only this chat's real compactor.
      compactor = ChatContextCompactor.new(chat)
      allow(compactor).to receive(:enabled_for_chat?).and_return(true)
      allow(ChatContextCompactor).to receive(:new).and_call_original
      allow(ChatContextCompactor).to receive(:new).with(chat).and_return(compactor)
      130.times do |i|
        chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "assistant event #{i}" } ])
      end
      checkpoint = ChatContextCompactor.maybe_compact!(chat)
      chat.create_provider_session!(
        provider: "codex",
        session_id: "codex-thread-1",
        transcript_jsonl: "{\"type\":\"full_uncompacted_session\"}\n"
      )
      mcp_config = Tempfile.new([ "syrus-chat-mcp", ".json" ])
      mcp_config.write({
        mcpServers: {
          "syrus-chat-sidecar" => {
            type: "stdio",
            command: "/app/bin/syrus-chat-sidecar",
            args: [],
            env: {},
            alwaysLoad: true
          }
        }
      }.to_json)
      mcp_config.flush

      received = nil
      runner = ->(**kwargs) {
        received = kwargs
        result_fixture(session_id: "codex-thread-2", transcript_jsonl: "{\"type\":\"turn\"}\n")
      }

      described_class.new(chat: chat, runner: runner).invoke(
        workspace_path: "/tmp/chat-workspace",
        prompt: "What changed?",
        log_sink: ->(*, **) { },
        mcp_config: mcp_config.path,
        resume_session_id: "codex-thread-1",
        stop_requested: -> { false },
        process_started: ->(_process) { }
      )

      texts = received[:resume_transcript_jsonl].lines.filter_map { |line| JSON.parse(line).dig("item", "text") }
      expect(texts).to include(a_string_including(checkpoint.summary))
      expect(received[:resume_transcript_jsonl]).to include("assistant event 129")
      expect(received[:resume_transcript_jsonl]).not_to include("full_uncompacted_session")
      expect(received[:resume_transcript_jsonl]).not_to include("assistant event 0")
    ensure
      mcp_config&.close!
    end
  end

  describe "#credentials_missing?" do
    it "reports missing Codex credentials" do
      user.update!(codex_api_key: nil)

      adapter = described_class.new(chat: chat)

      expect(adapter.credentials_missing?).to eq(true)
      expect(adapter.credentials_missing_message).to include("Codex credentials are missing")
    end
  end
end
