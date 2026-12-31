require "rails_helper"

RSpec.describe McpToolUsageRecorder do
  describe ".normalize" do
    it "normalizes Claude MCP tool names" do
      result = described_class.normalize("mcp__syrus-chat-sidecar__repo_info")

      expect(result.server_name).to eq("syrus-chat-sidecar")
      expect(result.tool_name).to eq("repo_info")
      expect(result.normalized_tool_name).to eq("repo_info")
    end

    it "normalizes Codex MCP tool names" do
      result = described_class.normalize("syrus-mcp-sidecar.read_live_state")

      expect(result.server_name).to eq("syrus-mcp-sidecar")
      expect(result.tool_name).to eq("read_live_state")
      expect(result.normalized_tool_name).to eq("read_live_state")
    end
  end

  describe ".advertised_tools" do
    around do |example|
      snapshot = Syrus::PluginRegistry.snapshot
      example.run
    ensure
      Syrus::PluginRegistry.restore(snapshot) if snapshot
    end

    let(:available_chat_tool_set) do
      Class.new do
        include Syrus::Plugin::ChatMcpToolSet

        def self.available_for?(_chat_session, tier:)
          tier.to_sym == :deferred
        end

        def self.tool_definitions(tier:)
          [ { name: "available_plugin_card_gap_tool", description: "Available", input_schema: {} } ]
        end
      end
    end

    let(:unavailable_chat_tool_set) do
      Class.new do
        include Syrus::Plugin::ChatMcpToolSet

        def self.available_for?(_chat_session, tier:)
          false
        end

        def self.tool_definitions(tier:)
          [ { name: "unavailable_plugin_card_gap_tool", description: "Unavailable", input_schema: {} } ]
        end
      end
    end

    let(:available_workflow_tool_set) do
      Class.new do
        include Syrus::Plugin::McpToolSet

        def self.available_for?(_repository)
          true
        end

        def self.tool_definitions
          [ { name: "available_plugin_workflow_gap_tool", description: "Available", input_schema: {} } ]
        end
      end
    end

    # The admin usage page asks for chat tools with no chat selected. Every
    # bundled plugin must answer that without raising: each raise counted
    # against the plugin's circuit breaker, so a few page loads hid that
    # plugin's chat tools from every chat in the process for the cooldown.
    it "lets every bundled plugin answer an unscoped chat listing without failing" do
      Syrus::PluginInvocation.runtime_health.reset!

      3.times { described_class.advertised_tools(surface: "chat") }

      expect(Syrus::PluginInvocation.runtime_health.failures.map { |failure| [ failure.plugin, failure.exception_class ] }).to be_empty
      expect(Syrus::PluginInvocation.runtime_health.circuits).to be_empty
    end

    it "derives advertised tools from core and available plugin registries" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "available_card_gap_plugin",
        version: "1.0.0",
        provides: {
          chat_mcp_tool_set: available_chat_tool_set,
          mcp_tool_set: available_workflow_tool_set
        }
      )
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "unavailable_card_gap_plugin",
        version: "1.0.0",
        provides: { chat_mcp_tool_set: unavailable_chat_tool_set }
      )

      core_chat_tools = McpToolRegistry.summaries(surface: :chat).map { |entry| entry[:tool_name].to_s }
      core_workflow_tools = (McpToolRegistry.summaries(surface: :workflow) + McpToolRegistry.summaries(surface: :agent_insight))
        .map { |entry| entry[:tool_name].to_s }

      expect(described_class.advertised_tools(surface: "chat")).to include(*core_chat_tools)
      expect(described_class.advertised_tools(surface: "workflow")).to include(*core_workflow_tools)
      expect(described_class.advertised_tools(surface: "chat")).to include("available_plugin_card_gap_tool")
      expect(described_class.advertised_tools(surface: "chat")).not_to include("unavailable_plugin_card_gap_tool")
      expect(described_class.advertised_tools(surface: "workflow", repository: nil)).to include("available_plugin_workflow_gap_tool")
    end
  end

  it "records workflow calls and completes them from Claude-style result ids" do
    run = Factories.job.initial_run

    described_class.record_workflow_tool_call(
      run: run,
      tool_name: "mcp__syrus-mcp-sidecar__submit_summary",
      tool_use_id: "toolu_1",
      tool_input: { "summary" => "Done" }
    )
    described_class.record_workflow_tool_result(
      run: run,
      tool_use_id: "toolu_1",
      content: [ { "type" => "text", "text" => "Saved." } ],
      error: false
    )

    usage = McpToolUsage.sole
    expect(usage).to have_attributes(
      surface: "workflow",
      provider: run.agent_provider,
      raw_tool_name: "mcp__syrus-mcp-sidecar__submit_summary",
      server_name: "syrus-mcp-sidecar",
      normalized_tool_name: "submit_summary",
      status: "completed",
      error: false,
      run_id: run.id,
      workflow_id: run.workflow_id,
      job_id: run.job_id
    )
    expect(usage.input_bytes).to be > 0
    expect(usage.result_bytes).to be > 0
    expect(usage.started_at).to be_present
    expect(usage.completed_at).to be_present
  end

  it "stores bounded error summaries without full result payloads" do
    run = Factories.job.initial_run

    described_class.record_workflow_tool_result(
      run: run,
      tool_name: "syrus-mcp-sidecar.read_live_state",
      tool_use_id: "toolu_err",
      content: { "message" => "x" * 1_000 },
      error: true
    )

    usage = McpToolUsage.sole
    expect(usage.status).to eq("failed")
    expect(usage.error).to eq(true)
    expect(usage.error_message_summary.length).to be <= McpToolUsage::ERROR_SUMMARY_MAX_LENGTH
  end

  it "tags workflow and chat convenience recorders with sidecar_mode=stdio by default" do
    run = Factories.job.initial_run

    described_class.record_workflow_tool_call(run: run, tool_name: "syrus-mcp-sidecar.read_live_state", tool_use_id: "t1", tool_input: {})

    expect(McpToolUsage.sole.sidecar_mode).to eq("stdio")
  end

  it "records workflow transcript calls under workspace authority" do
    run = Factories.job.initial_run

    described_class.record_workflow_tool_call(run: run, tool_name: "syrus-mcp-sidecar.read_live_state", tool_use_id: "t1", tool_input: {})

    expect(McpToolUsage.sole.authority).to eq("workspace")
  end

  it "does not infer operator-host authority from Local Mode chat transcript calls alone" do
    chat = ChatSession.create!(user: Factories.user, mode: "local")

    described_class.record_chat_tool_call(chat_session: chat, tool_name: "write_file", tool_use_id: "t1", tool_input: {})

    expect(McpToolUsage.sole.authority).to be_nil
  end

  it "does not record ordinary chat transcript calls as operator-host authority" do
    chat = ChatSession.create!(user: Factories.user)

    described_class.record_chat_tool_call(chat_session: chat, tool_name: "list_jobs", tool_use_id: "t1", tool_input: {})

    expect(McpToolUsage.sole.authority).to be_nil
  end

  describe ".record_dispatch" do
    let_it_be(:chat_user) { Factories.user }
    let_it_be(:chat) { ChatSession.create!(user: chat_user, repository: Factories.repository(user: chat_user)) }

    it "records a completed persistent-mode call+result pair from a successful MCP::Tool::Response" do
      response = described_class.record_dispatch(
        surface: "chat", tool_name: "list_jobs", tool_input: { detail: "compact" },
        sidecar_mode: "persistent", daemon_identity: { worker_id: "w1" }, chat_session: chat
      ) { MCP::Tool::Response.new([ { type: "text", text: "{}" } ]) }

      expect(response).to be_a(MCP::Tool::Response)
      usage = McpToolUsage.sole
      expect(usage).to have_attributes(
        surface: "chat",
        normalized_tool_name: "list_jobs",
        status: "completed",
        error: false,
        sidecar_mode: "persistent",
        daemon_worker_id: "w1",
        authority: nil,
        chat_session_id: chat.id
      )
      expect(usage.input_bytes).to be > 0
      expect(usage.result_bytes).to be > 0
    end

    it "records a failed result from an MCP::Tool::Response with error: true, without raising" do
      described_class.record_dispatch(
        surface: "chat", tool_name: "admin_overview", tool_input: {},
        sidecar_mode: "persistent", daemon_identity: { worker_id: "w1" }, chat_session: chat
      ) { MCP::Tool::Response.new([ { type: "text", text: JSON.generate(error: "not_authorized") } ], error: true) }

      usage = McpToolUsage.sole
      expect(usage.status).to eq("failed")
      expect(usage.error).to eq(true)
      expect(usage.error_class).to eq("McpToolError::AuthorizationDenied")
      expect(usage.error_message_summary).to be_present
    end

    it "classifies returned argument validation failures separately from backend exceptions" do
      described_class.record_dispatch(
        surface: "chat", tool_name: "search_chats", tool_input: { query: "" },
        sidecar_mode: "persistent", chat_session: chat
      ) { Mcp::Tools.invalid("query is required") }

      expect(McpToolUsage.sole).to have_attributes(
        status: "failed", error_class: "McpToolError::ArgumentValidation"
      )
    end

    it "records a failed result with error_class and re-raises when the block raises" do
      expect {
        described_class.record_dispatch(
          surface: "chat", tool_name: "read_workflow", tool_input: {},
          sidecar_mode: "persistent", daemon_identity: { worker_id: "w1" }, chat_session: chat
        ) { raise McpInvocationContext::Expired, "invocation token expired" }
      }.to raise_error(McpInvocationContext::Expired)

      usage = McpToolUsage.sole
      expect(usage.status).to eq("failed")
      expect(usage.error).to eq(true)
      expect(usage.error_class).to eq("McpInvocationContext::Expired")
      expect(usage.error_message_summary).to eq("invocation token expired")
      expect(usage.backtrace_excerpt).to be_present
      expect(usage.backtrace_excerpt.bytesize).to be <= McpToolUsageRecorder::BACKTRACE_MAX_BYTES
      expect(usage.backtrace_excerpt.lines.count).to be <= McpToolUsageRecorder::BACKTRACE_FRAME_LIMIT
    end

    it "records without a chat_session when the invocation context never resolved one" do
      described_class.record_dispatch(
        surface: "chat", tool_name: "list_jobs", tool_input: {}, sidecar_mode: "persistent"
      ) { MCP::Tool::Response.new([], error: true) }

      usage = McpToolUsage.sole
      expect(usage.chat_session_id).to be_nil
      expect(usage.status).to eq("failed")
      expect(usage.authority).to be_nil
    end

    it "records workflow dispatches under workspace authority" do
      run = Factories.job.initial_run

      described_class.record_dispatch(
        surface: "workflow", tool_name: "read_live_state", tool_input: {},
        sidecar_mode: "persistent", daemon_identity: { worker_id: "w1" }, run: run
      ) { MCP::Tool::Response.new([ { type: "text", text: "{}" } ]) }

      expect(McpToolUsage.sole.authority).to eq("workspace")
    end

    it "records chat dispatches under operator-host authority only when the tool response says it ran there" do
      local_chat = ChatSession.create!(user: chat_user, repository: Factories.repository(user: chat_user), mode: "local")

      described_class.record_dispatch(
        surface: "chat", tool_name: "write_file", tool_input: {},
        sidecar_mode: "persistent", daemon_identity: { worker_id: "w1" }, chat_session: local_chat
      ) do
        Mcp::Tools.with_execution_authority(
          MCP::Tool::Response.new([ { type: "text", text: "{}" } ]),
          "operator_host"
        )
      end

      expect(McpToolUsage.sole.authority).to eq("operator_host")
    end
  end

  it "passes error_class and backtrace excerpts through transcript result recorders when provided" do
    run = Factories.job.initial_run

    described_class.record_workflow_tool_result(
      run: run,
      tool_name: "syrus-mcp-sidecar.read_live_state",
      tool_use_id: "toolu_err",
      content: { "message" => "Internal error" },
      error: true,
      error_class: "RuntimeError",
      backtrace_excerpt: "app/services/mcp/tools/read_live_state_tool.rb:12"
    )

    usage = McpToolUsage.sole
    expect(usage.error_class).to eq("RuntimeError")
    expect(usage.backtrace_excerpt).to eq("app/services/mcp/tools/read_live_state_tool.rb:12")
  end
end
