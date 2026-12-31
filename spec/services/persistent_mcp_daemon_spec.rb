require "rails_helper"
require "rack/mock"
require "tmpdir"

RSpec.describe PersistentMcpDaemon do
  let(:data_root) { Dir.mktmpdir("syrus-persistent-mcp-daemon") }
  let(:daemon) { described_class.new }

  before { ENV["SYRUS_DATA_ROOT"] = data_root }

  after do
    ENV.delete("SYRUS_DATA_ROOT")
    FileUtils.rm_rf(data_root)
  end

  def set_feature(enabled)
    Feature.find_or_create_by!(slug: "persistent_mcp_sidecar") do |feature|
      feature.category = "Labs"
      feature.name = "Persistent MCP sidecar"
    end.update!(enabled: enabled)
    Feature.clear_enabled_cache!("persistent_mcp_sidecar")
  end

  def call(path, method: "GET", body: nil, headers: {})
    env = Rack::MockRequest.env_for(
      path,
      method: method,
      input: body,
      "CONTENT_TYPE" => "application/json",
      "HTTP_ACCEPT" => "application/json, text/event-stream",
      **headers
    )
    daemon.call(env)
  end

  def json_body(response)
    JSON.parse(response[2].first)
  end

  describe "#call" do
    describe "GET /healthz" do
      it "reports boot success, the enumerated tool set, and a successful no-op ping" do
        response = call("/healthz")

        expect(response[0]).to eq(200)
        body = json_body(response)
        expect(body["status"]).to eq("ok")
        expect(body["tools"]).to include("daemon_ping", "daemon_invocation_context", "list_jobs", "read_workflow")
        chat_names = McpToolRegistry.tools(surface: :chat).map { |tool| McpToolRegistry.tool_name_for(tool) }
        expect(body["tools"]).to include(*chat_names)
        expect(body["workflow_tools"]).to include("read_live_state", "submit_adversarial_review")
        expect(body["ping_ok"]).to be true
        expect(body["identity"]).to include(
          "worker_id" => WorkerStorageIdentity.key(data_root: data_root),
          "hostname" => SyrusVersion.hostname,
          "pid" => Process.pid
        )
      end

      it "advertises chat_tools and workflow_tools once role-partitioned workflow servers are wired in" do
        # This example asserts only the static capability and path advertisement.
        # Enumerating every role's real plugin workflow tools is what makes
        # /healthz slow (~10s) and is already covered by the example above.
        allow(daemon).to receive(:workflow_tools).and_return([])

        response = call("/healthz")

        expect(json_body(response)["capabilities"]).to eq([ "chat_tools", "workflow_tools" ])
        expect(json_body(response)["workflow_paths"]).to include(
          AgentRole::WORKFLOW_IMPLEMENT => "/mcp/workflow/workflow_implement",
          AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER => "/mcp/workflow/workflow_adversarial_reviewer"
        )
        expect(described_class::CAPABILITIES).to eq([ "chat_tools", "workflow_tools" ])
      end

      it "returns 503 when the no-op ping round trip does not succeed" do
        allow(daemon.mcp_server).to receive(:handle_json).and_wrap_original do |original, json|
          parsed = JSON.parse(json)
          if parsed["method"] == "ping"
            { jsonrpc: "2.0", id: parsed["id"], result: { unexpected: true } }.to_json
          else
            original.call(json)
          end
        end

        response = call("/healthz")

        expect(response[0]).to eq(503)
        expect(json_body(response)["status"]).to eq("error")
      end
    end

    describe "MCP transport at /mcp" do
      it "initializes and enumerates the daemon_ping tool over the real JSON-RPC transport" do
        init_response = call(
          "/mcp",
          method: "POST",
          body: {
            jsonrpc: "2.0",
            id: 1,
            method: "initialize",
            params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "spec", version: "1.0" } }
          }.to_json
        )

        expect(init_response[0]).to eq(200)
        init_body = json_body(init_response)
        expect(init_body.dig("result", "serverInfo", "name")).to eq("syrus-persistent-mcp-daemon")

        list_response = call(
          "/mcp",
          method: "POST",
          body: { jsonrpc: "2.0", id: 2, method: "tools/list" }.to_json
        )

        expect(list_response[0]).to eq(200)
        tool_names = json_body(list_response).dig("result", "tools").map { |tool| tool["name"] }
        expect(tool_names).to include("daemon_ping", "daemon_invocation_context", "list_jobs", "admin_overview")
      end
    end

    describe "workflow tool dispatch over role-partitioned /mcp/workflow/* paths" do
      let(:user) { Factories.user }
      let(:job) { Factories.job(user: user) }
      let(:run) { job.initial_run }
      let(:worker_id) { WorkerStorageIdentity.key(data_root: data_root) }

      before do
        PluginRecord.find_or_create_by!(name: "design_docs").update!(enabled: true, disableable: true)
      end

      def call_workflow_tool(path, name, token:, arguments: {})
        call(
          path,
          method: "POST",
          body: {
            jsonrpc: "2.0", id: 1, method: "tools/call",
            params: { name: name, arguments: arguments }
          }.to_json,
          headers: { "HTTP_X_SYRUS_INVOCATION_CONTEXT" => token }
        )
      end

      def call(path, method: "GET", body: nil, headers: {})
        env = Rack::MockRequest.env_for(
          path, method: method, input: body,
          "CONTENT_TYPE" => "application/json",
          "HTTP_ACCEPT" => "application/json, text/event-stream",
          **headers
        )
        daemon.call(env)
      end

      it "advertises different static tool lists for different workflow roles" do
        implement_response = call(
          described_class.workflow_role_path(AgentRole::WORKFLOW_IMPLEMENT),
          method: "POST",
          body: { jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json
        )
        adversarial_response = call(
          described_class.workflow_role_path(AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER),
          method: "POST",
          body: { jsonrpc: "2.0", id: 2, method: "tools/list" }.to_json
        )

        implement_names = json_body(implement_response).dig("result", "tools").map { |tool| tool["name"] }
        adversarial_names = json_body(adversarial_response).dig("result", "tools").map { |tool| tool["name"] }
        expect(implement_names).to include("read_live_state", "submit_summary")
        expect(implement_names).to include("list_design_docs")
        expect(implement_names).to include("list_delivery_tracks")
        expect(implement_names).not_to include("submit_adversarial_review")
        expect(adversarial_names).to include("read_live_state", "submit_adversarial_review")
        expect(adversarial_names).not_to include("submit_summary")
      end

      it "keeps step-kind-gated workflow tools registered for roles that can need them" do
        summary_response = call(
          described_class.workflow_role_path(AgentRole::WORKFLOW_SUMMARY_TEST_PLAN),
          method: "POST",
          body: { jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json
        )

        summary_names = json_body(summary_response).dig("result", "tools").map { |tool| tool["name"] }
        expect(summary_names).to include("submit_report", "submit_job_metadata")
      end

      it "dispatches a workflow tool by resolving a run-surface token against workflow registry policy" do
        token = McpInvocationContext.issue_for_run(run, worker_id: worker_id, provider: "claude")

        expect {
          response = call_workflow_tool(
            described_class.workflow_role_path(AgentRole::WORKFLOW_IMPLEMENT),
            "read_live_state",
            token: token
          )

          result = json_body(response)["result"]
          expect(result["isError"]).to be_falsey
          payload = JSON.parse(result.dig("content", 0, "text"))
          expect(payload.dig("run", "id")).to eq(run.id)
        }.to change(McpToolUsage, :count).by(1)

        usage = McpToolUsage.sole
        expect(usage).to have_attributes(
          surface: "workflow",
          normalized_tool_name: "read_live_state",
          status: "completed",
          sidecar_mode: "persistent",
          daemon_worker_id: worker_id,
          authority: "workspace",
          run_id: run.id,
          provider: "claude"
        )
      end

      # The stdio sidecar installs the capability authorization layer on every
      # workflow tool (Mcp::Sidecar.authorize_tool); the daemon's workflow route
      # did not, so a permission-gated workflow-only tool -- patch_workflow,
      # read_artifact -- reached its tool without ScheduledAuthorization ever
      # consulting the owner's rules for a scheduled run.
      it "runs the capability authorization layer for a gated workflow-only tool" do
        token = McpInvocationContext.issue_for_run(run, worker_id: worker_id, provider: "claude")
        allow(Permissions::ScheduledAuthorization).to receive(:route).and_call_original

        call_workflow_tool(
          described_class.workflow_role_path(AgentRole::WORKFLOW_IMPLEMENT),
          "read_artifact",
          token: token,
          arguments: { workflow_id: run.workflow.id, type: "pr_title" }
        )

        expect(Permissions::ScheduledAuthorization).to have_received(:route)
      end

      it "dispatches owner-scoped coworker chat discovery and reads over the persistent workflow route" do
        PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true)
        Syrus::PluginRegistry.clear_plugin_record_cache!
        Filters.subject(:chat_message)
        SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_message_fts")
        SearchRecord.connection.execute(<<~SQL)
          CREATE VIRTUAL TABLE chat_message_fts
          USING fts5(content, user_id UNINDEXED, chat_session_id UNINDEXED, chat_message_id UNINDEXED, role UNINDEXED, created_at UNINDEXED, tokenize = 'porter unicode61')
        SQL
        SearchRecord.connection.execute("CREATE TABLE IF NOT EXISTS chat_search_metadata (key TEXT PRIMARY KEY, value TEXT)")
        coworker = Coworkers::Coworker.create!(
          owner_user: user, name: "Maya", handle: "maya-daemon-chat-reader",
          workspace_repo: job.repository.remote_url
        )
        chat = ChatSession.create!(user: user, repository: job.repository, title: "Maya")
        Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
        owner_chat = ChatSession.create!(user: user, title: "Owner planning")
        owner_message = owner_chat.messages.create!(role: "user", content: { "text" => "ownerhistoryneedle" })
        hidden_owner_chat = ChatSession.create!(user: user, title: "Hidden owner planning")
        hidden_owner_chat.chat_participants.find_by!(user: user).update!(hidden_at: Time.current)
        hidden_owner_message = hidden_owner_chat.messages.create!(
          role: "user", content: { "text" => "hiddenownerhistoryneedle" }
        )
        other_coworker = Coworkers::Coworker.create!(
          owner_user: user, name: "Robin", handle: "robin-daemon-chat-reader",
          workspace_repo: job.repository.remote_url
        )
        other_coworker_chat = ChatSession.create!(user: user, title: "Robin")
        Coworkers::Chat.create!(coworker: other_coworker, chat_session: other_coworker_chat, role: "main")
        other_coworker_message = other_coworker_chat.messages.create!(
          role: "user", content: { "text" => "robinhistoryneedle" }
        )
        other_user = Factories.user
        inaccessible_chat = ChatSession.create!(user: other_user, title: "Private elsewhere")
        inaccessible_message = inaccessible_chat.messages.create!(role: "user", content: { "text" => "foreignhistoryneedle" })
        [ owner_message, hidden_owner_message, other_coworker_message, inaccessible_message ].each do |message|
          ChatMessageSearchIndex.insert(message)
        end
        # Cross-chat reads are descriptor-gated by default. Grant through the
        # production permission API so this exercises the same canonical
        # descriptors and cache invalidation as an operator update.
        coworker.permission_rules.update!(
          capability: "chats.read_shared", approval_policy: "auto", actor: user
        )
        coworker_job = Job.create!(
          user: user, repository: job.repository, kind: "coworker_task", priority: "low",
          origin: "coworkers", origin_id: coworker.id.to_s, issue_title: "Read chats"
        )
        workflow = Coworkers::Workflow.instantiate(job: coworker_job)
        coworker_run = Run.create!(job: coworker_job, user: user, step: workflow.steps.find_by!(kind: "coworker_run"),
          trigger_kind: "coworker_run", agent_provider: "codex")
        token = McpInvocationContext.issue_for_run(coworker_run, worker_id: worker_id, provider: "codex")
        path = described_class.workflow_role_path(AgentRole::COWORKER)

        list_response = call_workflow_tool(path, "list_chats", token: token)
        listed = JSON.parse(json_body(list_response).dig("result", "content", 0, "text")).fetch("chats")
        expect(listed.pluck("id")).to contain_exactly(chat.id)

        search_response = call_workflow_tool(
          path, "search_chats", token: token,
          arguments: { query: "ownerhistoryneedle", coworker_id: "syrus" }
        )
        search_results = JSON.parse(json_body(search_response).dig("result", "content", 0, "text")).fetch("results")
        expect(search_results).to be_empty

        hidden_search = call_workflow_tool(
          path, "search_chats", token: token,
          arguments: { query: "hiddenownerhistoryneedle", coworker_id: "syrus" }
        )
        expect(JSON.parse(json_body(hidden_search).dig("result", "content", 0, "text")).fetch("results")).to be_empty

        filtered_response = call_workflow_tool(
          path, "search_chats", token: token,
          arguments: { query: "robinhistoryneedle", coworker_id: other_coworker.id }
        )
        filtered_results = JSON.parse(json_body(filtered_response).dig("result", "content", 0, "text")).fetch("results")
        expect(filtered_results).to be_empty

        owner_filtered = Mcp::Tools::SearchChatsTool.call(
          server_context: { chat_session: owner_chat }, query: "robinhistoryneedle", coworker_id: other_coworker.id
        )
        expect(JSON.parse(owner_filtered.content.first.fetch(:text)).fetch("results").pluck("chat_session_id"))
          .to eq([ other_coworker_chat.id ])

        # The owner's global chats are outside this coworker's scope. The
        # unscoped chats.read_shared rule does not reach a scoped chat grant,
        # so the transcript read is held for the owner's decision instead of
        # exposing the transcript.
        read_response = call_workflow_tool(
          path, "read_chat_messages", token: token,
          arguments: { chat_session_id: owner_chat.id }
        )
        read_payload = JSON.parse(json_body(read_response).dig("result", "content", 0, "text"))
        expect(read_payload).to include("approval_policy" => "queue")
        expect(read_payload).not_to have_key("messages")

        foreign_search = call_workflow_tool(path, "search_chats", token: token, arguments: { query: "foreignhistoryneedle" })
        expect(JSON.parse(json_body(foreign_search).dig("result", "content", 0, "text")).fetch("results")).to be_empty
        foreign_read = call_workflow_tool(
          path, "read_chat_messages", token: token,
          arguments: { chat_session_id: inaccessible_chat.id }
        )
        expect(json_body(foreign_read).dig("result", "isError")).to be(true)
      end

      it "records a failed workflow usage row when the invocation token is invalid" do
        expect {
          response = call_workflow_tool(
            described_class.workflow_role_path(AgentRole::WORKFLOW_IMPLEMENT),
            "read_live_state",
            token: "not-a-valid-token"
          )
          result = json_body(response)["result"]
          expect(result["isError"]).to be true
          expect(result.dig("content", 0, "text")).to match(/Unauthorized: invocation context Malformed/)
        }.to change(McpToolUsage, :count).by(1)

        usage = McpToolUsage.sole
        expect(usage).to have_attributes(
          surface: "workflow",
          normalized_tool_name: "read_live_state",
          status: "failed",
          sidecar_mode: "persistent",
          run_id: nil,
          error_class: "McpInvocationContext::Malformed"
        )
      end
    end

    describe "chat tool dispatch over /mcp (PersistentMcpDaemon::ChatToolDispatch)" do
      let_it_be(:bootstrap_admin) { Factories.user(admin: true) }
      let(:user) { Factories.user }
      let(:repository) { Factories.repository(user: user) }
      let(:chat) { ChatSession.create!(user: user, repository: repository) }
      let(:worker_id) { WorkerStorageIdentity.key(data_root: data_root) }

      def call_tool(name, token:, arguments: {})
        call(
          "/mcp",
          method: "POST",
          body: {
            jsonrpc: "2.0", id: 1, method: "tools/call",
            params: { name: name, arguments: arguments }
          }.to_json,
          headers: { "HTTP_X_SYRUS_INVOCATION_CONTEXT" => token }
        )
      end

      def list_tools(token:)
        response = call(
          "/mcp",
          method: "POST",
          body: { jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json,
          headers: { "HTTP_X_SYRUS_INVOCATION_CONTEXT" => token }
        )

        json_body(response).dig("result", "tools").map { |tool| tool["name"] }
      end

      def chat_token(session, tier:, evaluator: false)
        McpInvocationContext.issue_for_chat(session, worker_id: worker_id, tier: tier.to_s, evaluator: evaluator)
      end

      def persistent_chat_tool_names(session, tier:, evaluator: false)
        list_tools(token: chat_token(session, tier: tier, evaluator: evaluator)) - %w[daemon_ping daemon_invocation_context]
      end

      it "matches the stdio sidecar's allowed chat tool names for representative chat contexts" do
        Feature.find_or_create_by!(slug: "coding_mode") { |feature| feature.category = "Labs"; feature.name = "Coding Mode" }
               .update!(enabled: true)
        Feature.clear_enabled_cache!("coding_mode")
        admin_chat = ChatSession.create!(user: bootstrap_admin, repository: Factories.repository(user: bootstrap_admin))
        coding_chat = ChatSession.create!(user: user, repository: repository, mode: "coding")
        local_chat = ChatSession.create!(user: user, repository: repository, mode: "local")

        [
          [ chat, :essential, false ],
          [ chat, :deferred, false ],
          [ admin_chat, :essential, false ],
          [ admin_chat, :deferred, false ],
          [ coding_chat, :essential, false ],
          [ coding_chat, :deferred, false ],
          [ local_chat, :essential, false ],
          [ local_chat, :deferred, false ],
          [ chat, :evaluator, true ]
        ].each do |session, tier, evaluator|
          expect(persistent_chat_tool_names(session, tier: tier, evaluator: evaluator)).to match_array(Mcp::Sidecar.chat_tool_names(session, tier: tier))
        end
      end

      it "lists and dispatches the eligible coworker surface" do
        scope = Syrus::EffectScope.new(label: "persistent daemon coworker surface")
        Coworkers::ChatExtension.install_into(scope)
        PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
        Syrus::PluginRegistry.clear_plugin_record_cache!
        allow(AgentMemory).to receive(:enabled?).and_return(true)
        coworker = Coworkers::Coworker.create!(
          owner_user: user, name: "Maya", handle: "maya-persistent", workspace_repo: repository.remote_url
        )
        coworker_chat = ChatSession.create!(user: user, repository: repository, title: "Maya")
        Coworkers::Chat.create!(coworker: coworker, chat_session: coworker_chat, role: "main")
        Coworkers::Create::DEFAULT_GRANTS.each do |capability, approval_policy|
          coworker.grants.create!(capability: capability, approval_policy: approval_policy)
        end

        essential = persistent_chat_tool_names(coworker_chat, tier: :essential)
        deferred = persistent_chat_tool_names(coworker_chat, tier: :deferred)
        expect(essential).to include(*%w[
          write_coworker_file edit_coworker_file move_coworker_file delete_coworker_file
          message_coworker manage_coworker_schedule write_memory read_memory
        ])
        expect(deferred).to include(
          "search_memories", "list_memories", "delete_memory", "publish_memory", "unpublish_memory"
        )

        response = call_tool(
          "list_jobs", token: chat_token(coworker_chat, tier: :essential), arguments: {}
        )
        expect(json_body(response).dig("result", "isError")).to be_falsey
      ensure
        scope&.dispose
      end

      it "advertises Mockups plugin tools to planning chats in essential and deferred tiers" do
        expected_names = %w[write_preview_file edit_preview_file render_preview show_preview close_preview]

        expect(persistent_chat_tool_names(chat, tier: :essential)).to include(*expected_names)
        expect(persistent_chat_tool_names(chat, tier: :deferred)).to include(*expected_names)
      end

      it "does not advertise Mockups plugin tools when the plugin gate rejects the chat mode" do
        local_chat = ChatSession.create!(user: user, repository: repository, mode: "local")

        expect(persistent_chat_tool_names(local_chat, tier: :essential)).not_to include(
          "write_preview_file",
          "edit_preview_file",
          "show_preview",
          "close_preview"
        )
      end

      it "dispatches a plugin chat tool authorized by stable tool name" do
        token = McpInvocationContext.issue_for_chat(chat, worker_id: worker_id, tier: "essential")

        response = call_tool("show_preview", token: token, arguments: { title: "Widget preview" })

        result = json_body(response)["result"]
        expect(result["isError"]).to be_falsey
        expect(JSON.parse(result.dig("content", 0, "text"))).to include("state" => "open", "file_count" => 0)
      end

      it "dispatches a session-conditional plugin tool absent from the daemon's static table" do
        admin_chat = ChatSession.create!(user: bootstrap_admin, repository: Factories.repository(user: bootstrap_admin))
        memory = AgentMemory::Entry.create!(user: user, kind: "feedback", scope: "global", content: "Original.")
        token = McpInvocationContext.issue_for_chat(admin_chat, worker_id: worker_id, tier: "essential")

        expect(persistent_chat_tool_names(admin_chat, tier: :essential)).to include("admin_read_memory_audit_history")
        expect(json_body(call("/healthz")).fetch("tools")).not_to include("admin_read_memory_audit_history")

        expect {
          response = call_tool("admin_read_memory_audit_history", token: token, arguments: { memory_id: memory.id })

          result = json_body(response)["result"]
          expect(result["isError"]).to be_falsey
          payload = JSON.parse(result.dig("content", 0, "text"))
          expect(payload).to include("memory_id" => memory.id, "deleted" => false)
          expect(payload.fetch("audit_events").map { |event| event.fetch("event_type") }).to eq([ "created" ])
        }.to change(McpToolUsage, :count).by(1)
      end

      it "does not expose worker-only workflow tools to ordinary planning chat list requests" do
        names = persistent_chat_tool_names(chat, tier: :essential) + persistent_chat_tool_names(chat, tier: :deferred)

        expect(names).not_to include("submit_adversarial_review")
      end

      it "dispatches an ordinary essential-tier chat tool for a ChatMcpTransportSelector-selected turn" do
        token = McpInvocationContext.issue_for_chat(chat, worker_id: worker_id, tier: "essential")

        response = call_tool("list_jobs", token: token)

        expect(response[0]).to eq(200)
        result = json_body(response)["result"]
        expect(result["isError"]).to be_falsey
        payload = JSON.parse(result.dig("content", 0, "text"))
        expect(payload["jobs"]).to eq([])
      end

      it "denies an admin-only tool for a non-admin chat session" do
        token = McpInvocationContext.issue_for_chat(chat, worker_id: worker_id, tier: "essential")

        response = call_tool("admin_overview", token: token)

        expect(response[0]).to eq(200)
        result = json_body(response)["result"]
        expect(result["isError"]).to be true
        expect(JSON.parse(result.dig("content", 0, "text"))["error"]).to eq("not_authorized")
      end

      it "dispatches an admin-only chat tool for an admin chat session" do
        admin_chat = ChatSession.create!(user: bootstrap_admin, repository: Factories.repository(user: bootstrap_admin))
        token = McpInvocationContext.issue_for_chat(admin_chat, worker_id: worker_id, tier: "essential")

        response = call_tool("admin_overview", token: token)

        expect(response[0]).to eq(200)
        result = json_body(response)["result"]
        expect(result["isError"]).to be_falsey
        expect(JSON.parse(result.dig("content", 0, "text"))).to have_key("total_users")
      end

      it "denies a deferred-tier tool called through the essential-tier token" do
        token = McpInvocationContext.issue_for_chat(chat, worker_id: worker_id, tier: "essential")

        response = call_tool("read_workflow", token: token, arguments: { workflow_id: 1 })

        result = json_body(response)["result"]
        expect(result["isError"]).to be true
        expect(JSON.parse(result.dig("content", 0, "text"))["error"]).to eq("not_authorized")
      end

      it "returns an Unauthorized tool error for an expired invocation token" do
        token = McpInvocationContext.issue_for_chat(chat, worker_id: worker_id, expires_in: -1.minute)

        response = call_tool("list_jobs", token: token)

        result = json_body(response)["result"]
        expect(result["isError"]).to be true
        expect(result.dig("content", 0, "text")).to match(/Unauthorized: invocation context Expired/)
      end

      describe "MCP usage recording at the dispatch boundary (McpToolUsageRecorder)" do
        it "records a completed usage row tagged sidecar_mode=persistent for a successful dispatch" do
          token = McpInvocationContext.issue_for_chat(chat, worker_id: worker_id, tier: "essential")

          expect { call_tool("list_jobs", token: token) }.to change(McpToolUsage, :count).by(1)

          usage = McpToolUsage.sole
          expect(usage).to have_attributes(
            surface: "chat",
            normalized_tool_name: "list_jobs",
            status: "completed",
            error: false,
            sidecar_mode: "persistent",
            daemon_worker_id: worker_id,
            authority: nil,
            chat_session_id: chat.id
          )
        end

        it "does not mark server-side Local Mode tools as operator-host authority" do
          Feature.find_or_create_by!(slug: "local_mode") { |feature| feature.category = "Labs"; feature.name = "Local Mode" }
                 .update!(enabled: true)
          Feature.clear_enabled_cache!("local_mode")
          local_chat = ChatSession.create!(user: user, repository: repository, mode: "local")
          token = McpInvocationContext.issue_for_chat(local_chat, worker_id: worker_id, tier: "essential")

          expect {
            call_tool(
              "create_coding_job",
              token: token,
              arguments: { title: "Local instrumentation", body: "Exercise Local Mode authority recording." }
            )
          }.to change(McpToolUsage, :count).by(1)

          usage = McpToolUsage.sole
          expect(usage).to have_attributes(
            surface: "chat",
            normalized_tool_name: "create_coding_job",
            status: "completed",
            sidecar_mode: "persistent",
            daemon_worker_id: worker_id,
            authority: nil,
            chat_session_id: local_chat.id
          )
        end

        it "does not mark disconnected Local Mode local tools as operator-host authority" do
          Feature.find_or_create_by!(slug: "local_mode") { |feature| feature.category = "Labs"; feature.name = "Local Mode" }
                 .update!(enabled: true)
          Feature.clear_enabled_cache!("local_mode")
          local_chat = ChatSession.create!(user: user, repository: repository, mode: "local")
          token = McpInvocationContext.issue_for_chat(local_chat, worker_id: worker_id, tier: "essential")

          expect { call_tool("git_status", token: token) }.to change(McpToolUsage, :count).by(1)

          usage = McpToolUsage.sole
          expect(usage).to have_attributes(
            surface: "chat",
            normalized_tool_name: "git_status",
            status: "failed",
            sidecar_mode: "persistent",
            daemon_worker_id: worker_id,
            authority: nil,
            chat_session_id: local_chat.id
          )
        end

        it "records completed Local Mode local tools under operator-host authority" do
          Feature.find_or_create_by!(slug: "local_mode") { |feature| feature.category = "Labs"; feature.name = "Local Mode" }
                 .update!(enabled: true)
          Feature.clear_enabled_cache!("local_mode")
          local_chat = ChatSession.create!(user: user, repository: repository, mode: "local")
          local_chat.create_local_daemon_session!(user: user).mark_connected!(repo: repository.slug, branch: "main")
          current_message = local_chat.messages.create!(
            role: "user",
            content: { "text" => "Show the working tree status." },
            sender_user: user
          )
          token = McpInvocationContext.issue_for_chat(
            local_chat,
            worker_id: worker_id,
            tier: "essential",
            current_message: current_message
          )
          responder = Thread.new do
            call = Timeout.timeout(60, Timeout::Error, "git_status was never dispatched to the local daemon") do
              loop do
                pending = LocalToolCall.find_by(chat_session: local_chat, tool_name: "git_status")
                break pending if pending

                sleep 0.05
              end
            end
            call.complete!(result: { status: "On branch main\nnothing to commit" })
          end

          expect { call_tool("git_status", token: token) }.to change(McpToolUsage, :count).by(1)
          responder.value

          usage = McpToolUsage.sole
          expect(usage).to have_attributes(
            surface: "chat",
            normalized_tool_name: "git_status",
            status: "completed",
            sidecar_mode: "persistent",
            daemon_worker_id: worker_id,
            authority: "operator_host",
            chat_session_id: local_chat.id
          )
        ensure
          responder&.kill if responder&.alive?
        end

        it "records a failed usage row for a not_authorized dispatch" do
          token = McpInvocationContext.issue_for_chat(chat, worker_id: worker_id, tier: "essential")

          expect { call_tool("admin_overview", token: token) }.to change(McpToolUsage, :count).by(1)

          usage = McpToolUsage.sole
          expect(usage).to have_attributes(
            surface: "chat",
            normalized_tool_name: "admin_overview",
            status: "failed",
            error: true,
            sidecar_mode: "persistent",
            chat_session_id: chat.id
          )
          expect(usage.error_message_summary).to match(/not_authorized/)
        end

        it "records a failed usage row -- without a chat_session -- for a rejection before the invocation context resolves" do
          token = McpInvocationContext.issue_for_chat(chat, worker_id: worker_id, expires_in: -1.minute)

          expect { call_tool("list_jobs", token: token) }.to change(McpToolUsage, :count).by(1)

          usage = McpToolUsage.sole
          expect(usage).to have_attributes(
            surface: "chat",
            normalized_tool_name: "list_jobs",
            status: "failed",
            error: true,
            sidecar_mode: "persistent",
            chat_session_id: nil,
            error_class: "McpInvocationContext::Expired"
          )
        end
      end
    end

    it "returns 404 for unknown paths" do
      response = call("/nope")

      expect(response[0]).to eq(404)
    end

    it "returns 404 for unknown workflow role paths instead of falling through to chat /mcp" do
      response = call("/mcp/workflow/not_a_role")

      expect(response[0]).to eq(404)
    end

    describe "invocation context passed to the MCP transport" do
      def forwarded_env(env)
        forwarded = nil
        allow(MCP::Server::Transports::StreamableHTTPTransport).to receive(:new).and_return(
          lambda do |request|
            forwarded = request
            [ 200, {}, [] ]
          end
        )
        expect(daemon.call(env).first).to eq(200)
        expect(forwarded).to be_present
        forwarded
      end

      def build_env(body:, headers: {})
        Rack::MockRequest.env_for(
          "/mcp",
          method: "POST",
          input: body,
          "CONTENT_TYPE" => "application/json",
          "HTTP_ACCEPT" => "application/json, text/event-stream",
          **headers
        )
      end

      def injected_body(env)
        result_env = forwarded_env(env)
        JSON.parse(result_env["rack.input"].read, symbolize_names: true)
      end

      it "merges the header token into params._meta under INVOCATION_CONTEXT_META_KEY" do
        body = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "daemon_ping" } }.to_json
        env = build_env(body: body, headers: { "HTTP_X_SYRUS_INVOCATION_CONTEXT" => "some-token" })

        parsed = injected_body(env)

        expect(parsed.dig(:params, :_meta, described_class::INVOCATION_CONTEXT_META_KEY.to_sym)).to eq("some-token")
      end

      it "preserves any _meta the request already carried" do
        body = { jsonrpc: "2.0", id: 1, method: "tools/call",
                 params: { name: "daemon_ping", _meta: { progressToken: "abc" } } }.to_json
        env = build_env(body: body, headers: { "HTTP_X_SYRUS_INVOCATION_CONTEXT" => "some-token" })

        parsed = injected_body(env)

        expect(parsed[:params][:_meta]).to include(
          progressToken: "abc",
          described_class::INVOCATION_CONTEXT_META_KEY.to_sym => "some-token"
        )
      end

      it "returns the env unchanged when no header is present" do
        body = { jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json
        env = build_env(body: body)

        result_env = forwarded_env(env)

        expect(result_env["rack.input"].read).to eq(body)
      end

      it "returns the env unchanged (without raising) for a malformed body even when the header is present" do
        env = build_env(body: "not json", headers: { "HTTP_X_SYRUS_INVOCATION_CONTEXT" => "some-token" })

        result_env = forwarded_env(env)

        expect(result_env["rack.input"].read).to eq("not json")
      end
    end
  end

  describe "#identity" do
    it "reuses WorkerStorageIdentity's stable per-data-root id" do
      identity = daemon.identity

      expect(identity[:worker_id]).to eq(WorkerStorageIdentity.key(data_root: data_root))
      expect(identity[:hostname]).to eq(SyrusVersion.hostname)
      expect(identity[:role]).to eq(SyrusVersion.role)
      expect(identity[:pid]).to eq(Process.pid)
    end

    it "is stable across daemon instances on the same data root" do
      expect(described_class.new.identity[:worker_id]).to eq(described_class.new.identity[:worker_id])
    end
  end

  describe "#start" do
    it "refuses to boot while the persistent_mcp_sidecar feature is disabled" do
      set_feature(false)
      expect(Puma::Server).not_to receive(:new)

      expect { daemon.start }.to raise_error(RuntimeError)
      expect(daemon).not_to be_started
    end

    it "boots a Puma::Server bound to the configured host/port when the feature is enabled" do
      set_feature(true)
      fake_thread = instance_double(Thread, join: nil)
      fake_server = instance_double(Puma::Server, add_tcp_listener: nil, run: fake_thread, stop: nil)
      expect(Puma::Server).to receive(:new).and_return(fake_server)

      result = daemon.start

      expect(result).to eq(daemon)
      expect(fake_server).to have_received(:add_tcp_listener).with(described_class::DEFAULT_HOST, described_class.port)
      expect(fake_server).to have_received(:run).with(true, thread_name: "persistent-mcp-daemon")

      daemon.join
      expect(fake_thread).to have_received(:join)

      daemon.stop
      expect(fake_server).to have_received(:stop).with(true)
    end

    it "refuses to start a second time on the same instance" do
      set_feature(true)
      fake_server = instance_double(Puma::Server, add_tcp_listener: nil, run: instance_double(Thread, join: nil), stop: nil)
      allow(Puma::Server).to receive(:new).and_return(fake_server)

      daemon.start

      expect { daemon.start }.to raise_error(RuntimeError)
      expect(daemon).to be_started
    end
  end

  describe "after a fork" do
    # Regression: the daemon runs in SolidQueue's fork supervisor and its
    # workers inherited the listening socket. A draining worker that outlived
    # a replaced supervisor kept the port bound with nothing serving it, so
    # the new supervisor could not bind and every Run's MCP health check
    # timed out.
    it "closes the inherited listener in the child and keeps it in the parent" do
      listener = TCPServer.new("127.0.0.1", 0)
      set_feature(true)
      stub_const("PersistentMcpDaemon", described_class.dup)
      allow(PersistentMcpDaemon).to receive(:auto_start_enabled?).and_return(true)
      server = instance_double(Puma::Server, binder: instance_double(Puma::Binder, ios: [ listener ]),
        add_tcp_listener: nil, run: instance_double(Thread))
      allow(Puma::Server).to receive(:new).and_return(server)
      supervisor = PersistentMcpDaemon.ensure_started
      expect(supervisor).to be_started

      pid = fork { exit!(listener.closed? && supervisor.started? ? 0 : 1) }
      _, status = Process.wait2(pid)

      expect(status.exitstatus).to eq(0)
      expect(listener).not_to be_closed
    ensure
      listener&.close unless listener&.closed?
    end
  end
end
