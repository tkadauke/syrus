require "rails_helper"

RSpec.describe Mcp::Sidecar do
  describe "stdio tool exceptions" do
    it "returns the exception class and a useful operator hint" do
      tool = Class.new(MCP::Tool) do
        tool_name "broken_tool"

        def self.call(server_context:)
          raise KeyError, "missing context"
        end
      end
      described_class.wrap_stdio_tool_dispatch(tool)

      response = tool.call(server_context: {})

      expect(response).to be_error
      expect(response.content.first[:text]).to include("Tool failed with KeyError", "report it to the operator")
      expect(response.content.first[:text]).not_to include("Internal error")
    end
  end

  before do
    feature = Feature.find_or_create_by!(slug: "video_walkthroughs") do |record|
      record.category = "Labs"
      record.name = "Walkthrough videos"
    end
    feature.update!(enabled: true)
  end

  let!(:bootstrap_admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server_for(chat_session, tier: :all)
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: described_class.chat_tools(chat_session, tier: tier),
      server_context: { chat_session: chat_session }
    )
  end

  def jsonrpc(server, method, id: 1, params: {})
    raw = server.handle_json({ jsonrpc: "2.0", id: id, method: method, params: params }.to_json)
    raw && JSON.parse(raw, symbolize_names: true)
  end

  def call_tool(server, name, arguments = {})
    jsonrpc(server, "tools/call", params: { name: name, arguments: arguments })
  end

  def response_payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  def with_chat_session_env(value)
    original = ENV["SYRUS_CHAT_SESSION_ID"]
    value.nil? ? ENV.delete("SYRUS_CHAT_SESSION_ID") : ENV["SYRUS_CHAT_SESSION_ID"] = value
    yield
  ensure
    original.nil? ? ENV.delete("SYRUS_CHAT_SESSION_ID") : ENV["SYRUS_CHAT_SESSION_ID"] = original
  end

  def with_current_message_env(value)
    original = ENV["SYRUS_CHAT_CURRENT_MESSAGE_ID"]
    value.nil? ? ENV.delete("SYRUS_CHAT_CURRENT_MESSAGE_ID") : ENV["SYRUS_CHAT_CURRENT_MESSAGE_ID"] = value
    yield
  ensure
    original.nil? ? ENV.delete("SYRUS_CHAT_CURRENT_MESSAGE_ID") : ENV["SYRUS_CHAT_CURRENT_MESSAGE_ID"] = original
  end

  def with_sidecar_env(values)
    originals = values.keys.to_h { |key| [ key, ENV[key] ] }
    values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    originals.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  describe "MCP handshake" do
    it "deduplicates plugin tools exposed in multiple tiers when requesting all tools" do
      names = described_class.chat_tools(chat_session, tier: :all).map { |tool| McpToolRegistry.tool_name_for(tool) }

      expect(names).to include("show_preview")
      expect(names).to eq(names.uniq)
    end

    it "responds to initialize with the chat sidecar server name" do
      response = jsonrpc(server_for(chat_session), "initialize", params: { protocolVersion: "2025-06-18", clientInfo: { name: "test", version: "1" }, capabilities: {} })

      expect(response[:result][:serverInfo]).to include(name: "syrus-chat-sidecar")
      expect(response[:result][:protocolVersion]).to be_a(String)
    end

    it "deduplicates protocol-visible tool names when all tiers are combined" do
      tool_names = described_class.chat_tool_names(chat_session, tier: :all)

      expect(tool_names).to eq(tool_names.uniq)
    end

    it "advertises only essential tools via the essential tools/list" do
      server = server_for(chat_session, tier: :essential)
      _ = jsonrpc(server, "initialize", id: 0)

      response = jsonrpc(server, "tools/list", id: 1)

      # Plugin tools are appended after core's, so subtracting them leaves
      # core's own ordered set -- which is what this example is about.
      plugin_names = described_class.plugin_tools_for(chat_session, tier: :essential)
                                   .map { |tool| McpToolRegistry.tool_name_for(tool) }
      tool_names = response[:result][:tools].map { |tool| tool[:name] } - plugin_names
      expect(tool_names).to eq(%w[
        attach_repository
        detach_repository
        propose_epic
        propose_job
        propose_epic_with_jobs
        list_proposals
        delete_proposal
        list_pending_actions
        withdraw_pending_action
        set_bookmark
        list_jobs
        search_jobs
        read_job
        inspect_workflow_outcome_overrides
        request_workflow_outcome_override
        list_open_agent_questions
        answer_agent_question
        list_epics
        read_epic
        approve_job
        close_job
        retry_job
        base_refresh_retry_job
        set_job_priority
        repo_info
        submit_chat_feedback
        rename_chat
        pin_chat
        unpin_chat
        suggest_next_step
        ask_user_question
        dismiss_chat_event
        mark_goal_completed
        mark_goal_blocked
        start_loop
        pause_loop
        resume_loop
        stop_loop
        list_loops
        hold_job
        hold_job_relaunches
        eject_train_member
        rebuild_merge_train
      ])
      expect(tool_names.size).to eq(43)
      expect(tool_names).not_to include("complete_implement_step")
    end

    it "exposes coding tools only in Coding Mode when the feature flag is on" do
      feature = Feature.find_or_create_by!(slug: "coding_mode") { |f| f.category = "Labs"; f.name = "Coding Mode" }
      feature.update!(enabled: true)
      coding_session = ChatSession.create!(user: user, repository: repository, mode: "coding")

      coding_tool_names = described_class.chat_tool_names(coding_session, tier: :essential)
      planning_tool_names = described_class.chat_tool_names(chat_session, tier: :essential)

      expect(coding_tool_names).to include("reset_workspace", "refresh_push_credentials", "cancel_coding_checkout", "complete_implement_step", "open_in_coding_mode", "submit_coding_changes")
      expect(planning_tool_names).not_to include("reset_workspace", "refresh_push_credentials", "cancel_coding_checkout", "complete_implement_step", "open_in_coding_mode", "submit_coding_changes")
    end

    it "hides coding tools in Coding Mode when the feature flag is off" do
      Feature.find_or_create_by!(slug: "coding_mode") { |f| f.category = "Labs"; f.name = "Coding Mode" }
              .update!(enabled: false)
      coding_session = ChatSession.create!(user: user, repository: repository, mode: "coding")

      tool_names = described_class.chat_tool_names(coding_session, tier: :essential)

      expect(tool_names).not_to include("reset_workspace", "refresh_push_credentials", "cancel_coding_checkout", "complete_implement_step", "open_in_coding_mode", "submit_coding_changes")
    end

    it "advertises specialty tools via the deferred tools/list" do
      server = server_for(chat_session, tier: :deferred)
      _ = jsonrpc(server, "initialize", id: 0)

      response = jsonrpc(server, "tools/list", id: 1)

      # Core's deferred set only: plugin-provided tools are advertised here
      # too, but naming them makes their plugins undeletable.
      tool_names = response[:result][:tools].map { |tool| tool[:name] }
      expect(tool_names).to include(*%w[
        update_pinned_context
        list_chats
        search_chats
        read_chat_messages
        add_epic_dependency
        remove_epic_dependency
        add_job_dependency
        remove_job_dependency
        get_job_diff
        list_tags
        create_tag
        add_job_tag
        remove_job_tag
        schedule_recurring
        schedule_wakeup
        list_wakeups
        cancel_wakeup
        list_scheduled_tasks
        pause_scheduled_task
        resume_scheduled_task
        delete_scheduled_task
        fire_scheduled_task_now
        pause_landing_queue
        resume_landing_queue
        list_repositories
        list_open_issues
        list_open_prs
        unapprove_job
        assign_job_to_epic
        remove_job_from_epic
      ])
      expect(tool_names).to include(
        "read_workflow",
        "read_run_transcript",
        "list_job_workflows",
        "read_pr",
        "rebase_job",
        "schedule_recurring",
        "list_scheduled_tasks",
        "pause_scheduled_task",
        "resume_scheduled_task",
        "delete_scheduled_task",
        "list_repo_documents",
        "read_repo_document"
      )
      expect(tool_names).not_to include("repo_info", "propose_job", "read_job", "rename_chat", "pin_chat", "unpin_chat", "ask_user_question")
    end

    it "assigns every chat MCP tool file to exactly one tier" do
      registry_names = McpToolRegistry.summaries(surface: :chat).map { |entry| entry[:tool_name].to_s }.sort

      essential_names = described_class.chat_tool_names(tier: :essential)
      deferred_names  = described_class.chat_tool_names(tier: :deferred)

      expect(essential_names & deferred_names).to be_empty
      expect((essential_names + deferred_names).sort).to eq(registry_names)
    end

    it "exposes deferred tool names through the deferred sidecar" do
      names = Mcp::Sidecar.chat_tool_names(chat_session, tier: :deferred)

      expect(names).to include("read_workflow", "assign_job_to_epic")
      expect(names).not_to include("repo_info", "rename_chat", "pin_chat", "unpin_chat", "ask_user_question", "admin_overview")
    end

    it "registers search_syrus_docs in DEFERRED_TOOLS" do
      expect(Mcp::Sidecar::CHAT_DEFERRED_TOOLS).to include(Mcp::Tools::SearchSyrusDocsTool)
      expect(Mcp::Sidecar.chat_tool_names(chat_session, tier: :deferred)).to include("search_syrus_docs")
    end

    it "keeps deferred tool schemas callable through the deferred server" do
      server = server_for(chat_session, tier: :deferred)
      _ = jsonrpc(server, "initialize", id: 0)

      response = jsonrpc(server, "tools/list", id: 1)

      expect(response[:result][:tools]).not_to be_empty
      response[:result][:tools].each do |tool|
        expect(tool[:inputSchema]).to include(type: "object"), "#{tool[:name]} has no object input schema"
        expect(tool[:description]).to be_present, "#{tool[:name]} has no description"
      end
    end

    it "keeps one deferred tool from each new MCP epic callable after deferred resolution" do
      admin = Factories.user(admin: true)
      grant_full_chat_access(admin)
      admin_repository = Factories.repository(user: admin)
      admin_session = ChatSession.create!(user: admin, repository: admin_repository, title: "Admin chat")
      server = server_for(admin_session, tier: :deferred)
      _ = jsonrpc(server, "initialize", id: 0)
      prerequisite = Factories.epic(user: admin, repository: admin_repository)
      dependent = Factories.epic(user: admin, repository: admin_repository)

      calls = {
        "list_chats" => {},
        "read_chat_messages" => { chat_session_id: admin_session.id },
        "add_epic_dependency" => { epic_id: dependent.id, depends_on_epic_id: prerequisite.id },
        "get_spending" => {}
      }

      calls.each do |tool_name, arguments|
        response = call_tool(server, tool_name, arguments)

        expect(response.dig(:result, :isError)).to be_falsey
      end

      expect(response_payload(call_tool(server, "list_chats"))[:chats].pluck(:id)).to include(admin_session.id)
      expect(dependent.reload.depends_on_epics).to contain_exactly(prerequisite)
    end

    it "does not advertise admin tools to non-admin users" do
      server = server_for(chat_session, tier: :deferred)
      _ = jsonrpc(server, "initialize", id: 0)

      response = jsonrpc(server, "tools/list", id: 1)

      tool_names = response[:result][:tools].map { |tool| tool[:name] }
      expect(tool_names).not_to include(
        "admin_overview",
        "admin_stuck_jobs",
        "admin_queue_detail",
        "admin_list_processes",
        "admin_list_runs",
        "admin_list_users",
        "admin_version",
        "admin_kill_process",
        "admin_reap_stale_runs",
        "admin_pause_polling",
        "admin_unpause_polling",
        "admin_pause_runs",
        "admin_unpause_runs",
        "admin_clear_github_cache",
        "admin_pause_user_scheduling",
        "admin_unpause_user_scheduling",
        "admin_retry_step",
        "admin_cleanup_workspace",
        "admin_refresh_installations",
        "force_fail_job"
      )
    end

    it "exposes every chat tool advertised in the agent environment snapshot" do
      essential_server = server_for(chat_session)
      deferred_server = server_for(chat_session, tier: :deferred)
      _ = jsonrpc(essential_server, "initialize", id: 0)
      _ = jsonrpc(deferred_server, "initialize", id: 0)

      essential_response = jsonrpc(essential_server, "tools/list", id: 1)
      deferred_response = jsonrpc(deferred_server, "tools/list", id: 2)

      tool_names = essential_response[:result][:tools].map { |tool| tool[:name] } +
        deferred_response[:result][:tools].map { |tool| tool[:name] }
      # The snapshot must not promise a tool the chat cannot call, so the
      # comparison is against what it actually advertises for this session --
      # which is plugin-dependent.
      advertised_tool_names = AgentEnvironmentSnapshot.chat_tool_groups_for(chat_session).values.flatten
      expect(advertised_tool_names).not_to be_empty
      expect(tool_names).to include(*advertised_tool_names)
    end

    it "advertises admin tools to admin users" do
      admin = Factories.user(admin: true)
      admin_session = ChatSession.create!(user: admin, repository: Factories.repository(user: admin))
      server = server_for(admin_session, tier: :essential)
      _ = jsonrpc(server, "initialize", id: 0)

      response = jsonrpc(server, "tools/list", id: 1)

      tool_names = response[:result][:tools].map { |tool| tool[:name] }
      expect(tool_names).to include(
        "admin_overview",
        "admin_stuck_jobs",
        "admin_queue_detail",
        "admin_list_processes",
        "admin_list_runs",
        "admin_list_users",
        "admin_version",
        "admin_kill_process",
        "admin_reap_stale_runs",
        "admin_pause_polling",
        "admin_unpause_polling",
        "admin_pause_runs",
        "admin_unpause_runs",
        "admin_clear_github_cache",
        "admin_pause_user_scheduling",
        "admin_unpause_user_scheduling",
        "admin_retry_step",
        "admin_cleanup_workspace",
        "admin_refresh_installations",
        "force_fail_job"
      )
      # Plugin-provided admin tools (agent_memory's audit history) are advertised
      # per session rather than through the registry, so the sessionless list
      # covers only the core ones.
      plugin_tool_names = described_class.plugin_tools_for(admin_session, tier: :essential)
                                         .map { |tool| McpToolRegistry.tool_name_for(tool) }
      admin_tool_names = tool_names.select { |name| name.start_with?("admin_") || name == "force_fail_job" } - plugin_tool_names
      expect(described_class.chat_tool_names(tier: :essential)).to include(*admin_tool_names)
      expect(described_class.chat_tool_names(tier: :deferred)).not_to include(*tool_names.grep(/\Aadmin_/))
    end

    it "advertises the repair toolkit to repositoryless admin chats" do
      admin = Factories.user(admin: true)
      admin_session = ChatSession.create!(user: admin)

      tool_names = described_class.tool_names(admin_session, tier: :essential)

      expect(tool_names).to include(
        "reconcile_job_state",
        "force_state_transition",
        "cancel_stale_work",
        "reenqueue_work",
        "repair_queue_affinity",
        "force_rebase",
        "detach_job",
        "restack_epic",
        "force_landing_recheck",
        "manual_agentic_run",
        "adopt_current_pr_head",
        "replace_pr_branch_with_workflow_output",
        "retry_from_current_pr_branch",
        "refresh_pr_checks",
        "rerun_ci_repair",
        "mark_ci_repair_noop",
        "override_landing_blocker_once",
        "wake_landing_queue"
      )
    end

    it "does not advertise the repair toolkit to non-admin chats" do
      non_admin_session = ChatSession.create!(user: user)

      tool_names = described_class.tool_names(non_admin_session, tier: :essential)

      expect(tool_names).not_to include(
        "reconcile_job_state",
        "force_rebase",
        "detach_job",
        "restack_epic",
        "rerun_ci_repair",
        "override_landing_blocker_once"
      )
    end
  end

  describe "plugin chat MCP tool sets", :reset_plugin_registry do
    around do |ex|
      Syrus::PluginRegistry.reset!
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "claude_agent",
        version: Syrus::PluginApi.default_version,
        provides: {
          agent_provider: AgentProviders::Claude,
          chat_provider:  ChatProviders::Claude
        }
      )
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "codex_agent",
        version: Syrus::PluginApi.default_version,
        provides: {
          agent_provider: AgentProviders::Codex,
          chat_provider:  ChatProviders::Codex
        }
      )
      ex.run
      Syrus::PluginRegistry.reset!
    end

    let(:stub_tool_set) do
      Class.new do
        include Syrus::Plugin::ChatMcpToolSet

        def self.available_for?(_chat_session, tier:) = tier == :deferred

        def self.tool_definitions(tier:)
          [ { name: "chat_plugin_ping", description: "Ping through a chat plugin.", input_schema: {} } ]
        end

        def handle(_tool_name, _params, _context)
          MCP::Tool::Response.new([ { type: "text", text: "chat pong" } ])
        end
      end
    end

    it "advertises and dispatches enabled chat MCP plugin tools for matching tiers" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "chat-plugin",
        version: "0.1.0",
        provides: { chat_mcp_tool_set: stub_tool_set }
      )
      server = server_for(chat_session, tier: :deferred)
      _ = jsonrpc(server, "initialize", id: 0)

      list = jsonrpc(server, "tools/list", id: 1)
      expect(list.dig(:result, :tools).map { |tool| tool[:name] }).to include("chat_plugin_ping")
      expect(described_class.tool_names(chat_session, tier: :deferred)).to include("chat_plugin_ping")

      adapted_tool = described_class.mcp_tools_for(stub_tool_set, tier: :deferred, chat_session: chat_session).sole
      expect(adapted_tool.capability_descriptor).to have_attributes(
        capability: "chat_plugin_ping@v1",
        operation: "chat_plugin_ping/chat_plugin_ping@v1",
        effects: [ :local_read ]
      )

      response = call_tool(server, "chat_plugin_ping")
      expect(response.dig(:result, :content, 0, :text)).to eq("chat pong")
    end

    it "skips a failing tool set, advertises the rest, and records plugin health" do
      health = Syrus::PluginRuntimeHealth.new
      Syrus::PluginInvocation.runtime_health = health
      failing = Class.new do
        include Syrus::Plugin::ChatMcpToolSet
        def self.available_for?(_chat_session, tier:) = true
        def self.tool_definitions(tier:) = []
      end
      [ failing, stub_tool_set ].each_with_index do |tool_set, index|
        Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "chat-plugin-#{index}", version: "0.1.0", provides: { chat_mcp_tool_set: tool_set }
        )
      end
      failing.define_singleton_method(:tool_definitions) { |tier:| raise "discovery exploded" }

      names = described_class.plugin_tools_for(chat_session, tier: :deferred)
        .map { |tool| McpToolRegistry.tool_name_for(tool) }

      expect(names).to include("chat_plugin_ping")
      expect(health.failures.last).to have_attributes(
        extension_point: "chat_mcp_tool_set", operation: "tool_definitions"
      )
    ensure
      Syrus::PluginInvocation.runtime_health = Syrus::PluginRuntimeHealth.new
    end

    it "preserves legacy plugin tools whose MCP-valid names start with a digit" do
      edge_tool_set = Class.new do
        include Syrus::Plugin::ChatMcpToolSet

        def self.available_for?(_chat_session, tier:) = tier == :deferred
        def self.tool_definitions(tier:) = [ { name: "1password", description: "Inspect an account.", input_schema: {} } ]

        def handle(_tool_name, _params, _context)
          MCP::Tool::Response.new([ { type: "text", text: "account" } ])
        end
      end
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "edge-tool-plugin",
        version: "0.1.0",
        provides: { chat_mcp_tool_set: edge_tool_set }
      )

      tool = described_class.mcp_tools_for(edge_tool_set, tier: :deferred, chat_session: chat_session).sole

      expect(tool.tool_name).to eq("1password")
      expect(tool.capability_descriptor).to have_attributes(
        capability: "legacy.1password@v1",
        operation: "legacy.1password/legacy.1password@v1"
      )
      expect(tool.call(server_context: { chat_session: chat_session }).content).to include(type: "text", text: "account")
    end

    it "does not advertise disabled chat MCP plugin tools" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "chat-plugin",
        version: "0.1.0",
        provides: { chat_mcp_tool_set: stub_tool_set }
      )
      PluginRecord.find_by!(name: "chat-plugin").update!(enabled: false)

      tool_names = described_class.tool_names(chat_session, tier: :deferred)

      expect(tool_names).not_to include("chat_plugin_ping")
    end

    it "does not advertise chat MCP plugin tools when available_for? rejects the tier" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "chat-plugin",
        version: "0.1.0",
        provides: { chat_mcp_tool_set: stub_tool_set }
      )

      tool_names = described_class.tool_names(chat_session, tier: :essential)

      expect(tool_names).not_to include("chat_plugin_ping")
    end

    it "advertises a plugin tool only once when the all tier spans essential and deferred" do
      both_tiers_tool_set = Class.new do
        include Syrus::Plugin::ChatMcpToolSet

        def self.available_for?(_chat_session, tier:) = %i[essential deferred].include?(tier.to_sym)
        def self.tool_definitions(tier:) = [ { name: "both_tiers_ping", description: "Ping from either tier.", input_schema: {} } ]

        def handle(_tool_name, _params, _context)
          MCP::Tool::Response.new([ { type: "text", text: "pong" } ])
        end
      end
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "both-tiers-plugin",
        version: "0.1.0",
        provides: { chat_mcp_tool_set: both_tiers_tool_set }
      )

      tool_names = described_class.tool_names(chat_session, tier: :all)

      expect(tool_names.count("both_tiers_ping")).to eq(1)
    end
  end

  describe ".chat" do
    it "builds a chat server context from a session id" do
      sidecar = described_class.chat(session_id: chat_session.id)

      expect(sidecar.instance_variable_get(:@server_name)).to eq("syrus-chat-sidecar")
      expect(sidecar.instance_variable_get(:@server_context).call[:chat_session]).to eq(chat_session)
    end

    it "loads the current message from an explicit current_message_id" do
      message = chat_session.messages.create!(role: "assistant", content: { "text" => "Confirm?" })
      sidecar = described_class.chat(session_id: chat_session.id, current_message_id: message.id)

      expect(sidecar.instance_variable_get(:@server_context).call[:current_message]).to eq(message)
    end

    it "records stdio tool exceptions and returns their class with an operator hint" do
      raising_tool = Class.new(MCP::Tool) do
        tool_name "explode_stdio"
        description "Raise for stdio usage recording."
        input_schema(properties: {})

        def self.call(server_context:)
          raise RuntimeError, "boom"
        end
      end
      sidecar = described_class.new(
        server_name: described_class::CHAT_ESSENTIAL_SERVER,
        tools: -> { [ raising_tool ] },
        server_context: -> { { chat_session: chat_session } }
      )
      server = sidecar.build_server

      response = call_tool(server, "explode_stdio")

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include(
        "Tool failed with RuntimeError", "report it to the operator"
      )
      usage = McpToolUsage.sole
      expect(usage).to have_attributes(
        surface: "chat",
        normalized_tool_name: "explode_stdio",
        status: "failed",
        error: true,
        error_class: "RuntimeError",
        sidecar_mode: "stdio",
        chat_session_id: chat_session.id
      )
      expect(usage.error_message_summary).to eq("boom")
      expect(usage.backtrace_excerpt).to be_present
      expect(usage.backtrace_excerpt.bytesize).to be <= McpToolUsageRecorder::BACKTRACE_MAX_BYTES
    end

    it "uses the deferred server name for deferred chat tools" do
      sidecar = described_class.chat(session_id: chat_session.id, tier: :deferred)

      expect(sidecar.instance_variable_get(:@server_name)).to eq("syrus-chat-deferred-sidecar")
    end

    it "accepts an explicit protocol-visible server name" do
      sidecar = described_class.chat(session_id: chat_session.id, server_name: "custom-chat-sidecar")

      expect(sidecar.instance_variable_get(:@server_name)).to eq("custom-chat-sidecar")
    end
  end


  describe "local mode labs flag" do
    let(:local_mode_tools) { %w[read_file write_file list_files run_command git_diff git_status complete_implement_step] }

    def enable_local_mode
      feature = Feature.find_or_initialize_by(slug: "local_mode")
      feature.update!(category: "Labs", name: "Local Mode", enabled: true)
    end

    it "does not advertise local mode tools for non-local sessions even when feature is enabled" do
      enable_local_mode

      names = described_class.chat_tool_names(chat_session, tier: :essential)

      expect(names).not_to include(*local_mode_tools)
    end

    it "advertises local mode tools when feature is enabled and session mode is local" do
      enable_local_mode
      local_session = ChatSession.create!(user: user, repository: repository, mode: "local")

      names = described_class.chat_tool_names(local_session, tier: :essential)

      expect(names).to include(*local_mode_tools)
    end

    it "does not advertise local mode tools when feature is disabled even in local mode" do
      allow(Feature).to receive(:local_mode_enabled?).and_return(false)
      local_session = ChatSession.create!(user: user, repository: repository, mode: "local")

      names = described_class.chat_tool_names(local_session, tier: :essential)

      expect(names).not_to include(*local_mode_tools)
    end

    it "includes local mode tools in the tool tier coverage check when session is nil" do
      all_essential = described_class.chat_tool_names(nil, tier: :essential)

      expect(all_essential).to include(*local_mode_tools)
    end
  end
end
