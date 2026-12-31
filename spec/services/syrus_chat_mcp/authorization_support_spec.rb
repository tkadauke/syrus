require "rails_helper"

RSpec.describe Mcp::Tools::AuthorizationSupport do
  # Consume the first-user admin-promotion slot so the test user is not auto-promoted.
  let_it_be(:_bootstrap_admin) { Factories.user(admin: true) }

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  let(:tool) do
    Class.new do
      extend Mcp::Tools::AuthorizationSupport
    end
  end

  def with_context
    described_class.with_server_context({ chat_session: chat_session }) { yield }
  end

  it "finds jobs belonging to the current user" do
    job = Factories.job_with_run(repository: repository)

    expect(with_context { tool.find_job!(job.id) }).to eq(job)
  end

  it "raises AuthorizationError when find_job! sees another user's job" do
    other_user = Factories.user
    other_job = Factories.job_with_run(repository: Factories.repository(user: other_user))

    expect { with_context { tool.find_job!(other_job.id) } }
      .to raise_error(described_class::NotAccessible)
  end

  context "when the user is an admin" do
    let(:user) { Factories.user(admin: true) }

    it "find_job! can access another user's job" do
      other_job = Factories.job_with_run(repository: Factories.repository(user: Factories.user))

      expect(with_context { tool.find_job!(other_job.id) }).to eq(other_job)
    end

    it "find_epic! can access another user's epic" do
      other_epic = Factories.epic(user: Factories.user)

      expect(with_context { tool.find_epic!(other_epic.id) }).to eq(other_epic)
    end

    it "find_workflow! can access another user's workflow" do
      other_job = Factories.job_with_run(repository: Factories.repository(user: Factories.user))
      other_workflow = other_job.latest_workflow

      expect(with_context { tool.find_workflow!(other_workflow.id) }).to eq(other_workflow)
    end

    it "find_run! can access another user's run" do
      other_job = Factories.job_with_run(repository: Factories.repository(user: Factories.user))
      other_run = other_job.initial_run

      expect(with_context { tool.find_run!(other_run.id) }).to eq(other_run)
    end

    it "authorize_resource! passes any resource through" do
      other_job = Factories.job_with_run(repository: Factories.repository(user: Factories.user))

      expect(with_context { tool.authorize_resource!(other_job) }).to eq(other_job)
    end

    it "find_chat_session! can still access the caller's own soft-deleted chat session" do
      deleted_chat = ChatSession.create!(user: user, repository: repository)
      deleted_chat.soft_delete_by!(user)

      expect(with_context { tool.find_chat_session!(deleted_chat.id) }).to eq(deleted_chat)
    end

    it "find_chat_session! still cannot access another user's chat session" do
      other_user = Factories.user
      other_chat = ChatSession.create!(user: other_user, repository: Factories.repository(user: other_user))

      expect { with_context { tool.find_chat_session!(other_chat.id) } }
        .to raise_error(described_class::NotAccessible)
    end
  end

  it "restricts find_job! to allowed_job_ids when the context limits scope" do
    allowed_job = Factories.job_with_run(repository: repository)
    blocked_job = Factories.job_with_run(repository: repository)

    restricted = McpToolContext.new(
      surface: :chat, role: AgentRole::CHAT_PLANNER, user: user,
      allowed_job_ids: [ allowed_job.id ]
    )
    allow(McpToolContext).to receive(:from_server_context).and_return(restricted)

    with_context do
      expect(tool.find_job!(allowed_job.id)).to eq(allowed_job)
      expect { tool.find_job!(blocked_job.id) }
        .to raise_error(described_class::NotAccessible)
    end
  end

  it "finds workflows belonging to the current user" do
    job = Factories.job_with_run(repository: repository)
    workflow = job.latest_workflow

    expect(with_context { tool.find_workflow!(workflow.id) }).to eq(workflow)
  end

  it "raises AuthorizationError when find_workflow! sees another user's workflow" do
    other_workflow = Factories.job_with_run(repository: Factories.repository(user: Factories.user)).latest_workflow

    expect { with_context { tool.find_workflow!(other_workflow.id) } }
      .to raise_error(described_class::NotAccessible)
  end

  it "finds runs belonging to the current user" do
    run = Factories.job_with_run(repository: repository).initial_run

    expect(with_context { tool.find_run!(run.id) }).to eq(run)
  end

  it "raises AuthorizationError when find_run! sees another user's run" do
    other_run = Factories.job_with_run(repository: Factories.repository(user: Factories.user)).initial_run

    expect { with_context { tool.find_run!(other_run.id) } }
      .to raise_error(described_class::NotAccessible)
  end

  it "finds chat sessions belonging to the current user" do
    other_chat = ChatSession.create!(user: user, repository: repository)

    expect(with_context { tool.find_chat_session!(other_chat.id) }).to eq(other_chat)
  end

  it "raises AuthorizationError when find_chat_session! sees another user's chat session" do
    other_user = Factories.user
    other_chat = ChatSession.create!(user: other_user, repository: Factories.repository(user: other_user))

    expect { with_context { tool.find_chat_session!(other_chat.id) } }
      .to raise_error(described_class::NotAccessible)
  end

  it "raises AuthorizationError when find_chat_session! is given a non-existent id" do
    expect { with_context { tool.find_chat_session!(ChatSession.maximum(:id).to_i + 999) } }
      .to raise_error(described_class::NotAccessible)
  end

  it "raises AuthorizationError when find_chat_session! sees a soft-deleted chat session, even the current one's own" do
    deleted_chat = ChatSession.create!(user: user, repository: repository)
    deleted_chat.soft_delete_by!(user)

    expect { with_context { tool.find_chat_session!(deleted_chat.id) } }
      .to raise_error(described_class::NotAccessible)
  end


  it "returns a not_authorized tool error when registered tools raise AuthorizationError" do
    raising_tool = Class.new(MCP::Tool) do
      tool_name "raising_tool"
      input_schema(properties: {})

      class << self
        def call(server_context:)
          raise Mcp::Tools::AuthorizationSupport::AuthorizationError, "blocked"
        end
      end
    end

    server = MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ Mcp::Sidecar.authorize_tool(raising_tool) ],
      server_context: { chat_session: chat_session }
    )

    raw = server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "raising_tool", arguments: {} }
    }.to_json)
    response = JSON.parse(raw, symbolize_names: true)
    payload = JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)

    expect(response[:result][:isError]).to be(true)
    expect(payload).to eq(error: "not_authorized", reason: "blocked")
  end

  describe ".pending_coworker_approval" do
    let(:coworker) do
      Coworkers::Coworker.create!(
        owner_user: user, name: "Maya", handle: "maya", workspace_repo: repository.remote_url
      )
    end
    let(:coworker_tool) do
      Class.new(MCP::Tool) do
        tool_name "read_custom_data"
        input_schema(properties: { query: { type: "string" } }, required: %w[query])
      end
    end
    let(:permission_descriptor) do
      generated = Permissions::CapabilityDescriptorAdapter.for_registry_entry(
        tool_name: "read_custom_data", capability: "custom.read", mutation: false,
        required_roles: [ AgentRole::COWORKER_CHAT ]
      )
      Permissions::CapabilityDescriptor.new(**generated.to_h.merge(
        defaults: { AgentRole::COWORKER_CHAT => :ask }
      ))
    end
    let(:catalog_descriptor) do
      Mcp::CoworkerToolCatalog::Descriptor.new(
        tool_name: "read_custom_data", capability: "custom.read", ungated: false,
        tier: :essential, tool: coworker_tool, provider: nil
      )
    end
    let(:registry_entry) { Struct.new(:tool, :descriptor).new(coworker_tool, permission_descriptor) }

    before do
      Coworkers::Chat.create!(coworker:, chat_session:, role: "main")
      assigned_coworker = coworker
      chat_session.define_singleton_method(:coworker) { assigned_coworker }
      allow(Mcp::CoworkerToolCatalog).to receive(:resolve).and_return(catalog_descriptor)
      allow(McpToolRegistry).to receive(:entries).and_call_original
      allow(McpToolRegistry).to receive(:entries).with(surface: :coworker).and_return([ registry_entry ])
      grant_descriptor = Coworkers::GrantCatalog::Descriptor.new(
        name: "custom.read", label: "Read", description: "Read custom data", maximum_policy: "auto",
        tools: [ "read_custom_data" ], scope_options_callback: nil, scope_label_callback: nil, valid_scope_callback: nil
      )
      allow(Coworkers::GrantCatalog).to receive(:fetch).and_call_original
      allow(Coworkers::GrantCatalog).to receive(:fetch).with("custom.read").and_return(grant_descriptor)
    end

    it "creates and anchors one compound request through the production dispatch helper" do
      message = chat_session.messages.create!(role: "assistant", content: { "text" => "Read customers?" })
      current_message = Mcp::Tools::CurrentMessage.new(chat_session)

      response = described_class.pending_coworker_approval(
        coworker_tool, { chat_session:, current_message: }, { query: "customers" }
      )
      payload = JSON.parse(response.content.first[:text])
      request = ChatPendingAction.find(payload.fetch("pending_action_id"))
      expect(payload).not_to have_key("authorization_request_id")

      expect(payload).to include(
        "message" => "Waiting for the owner to decide the required permissions.",
        "approval_policy" => "queue"
      )
      expect(message.reload.pending_action_id).to eq(request.id)
      expect(request).to be_authorization_request
      expect(request.authorization_items.pluck(:kind)).to contain_exactly("operation")
    end

    it "does not let a legacy automatic grant bypass unified invocation approval" do
      coworker.grants.create!(capability: "custom.read", approval_policy: "auto")

      response = described_class.pending_coworker_approval(
        coworker_tool, { chat_session: }, { query: "customers" }
      )
      request_id = JSON.parse(response.content.first[:text]).fetch("pending_action_id")

      expect(ChatPendingAction.find(request_id).authorization_items.pluck(:kind)).to eq([ "operation" ])
    end

    it "clears an autonomy refusal left by a preceding tool call" do
      server_context = { chat_session:, coworker_job_autonomy_refusal: "Previous budget refusal" }

      response = described_class.pending_coworker_approval(
        coworker_tool, server_context, { query: "customers" }
      )
      request_id = JSON.parse(response.content.first[:text]).fetch("pending_action_id")

      expect(server_context).not_to have_key(:coworker_job_autonomy_refusal)
      expect(ChatPendingAction.find(request_id).payload).not_to have_key("autonomy_refusal_reason")
    end

    it "enforces policy without creating a generic request for tools whose effect is an approval card" do
      allow(Mcp::CoworkerToolCatalog).to receive(:resolve).and_return(
        Mcp::CoworkerToolCatalog::Descriptor.new(
          tool_name: "read_custom_data", capability: "custom.read", ungated: false,
          approval_effect: true, tier: :essential, tool: coworker_tool, provider: nil
        )
      )

      expect {
        expect(described_class.pending_coworker_approval(
          coworker_tool, { chat_session: }, { query: "customers" }
        )).to be_nil
      }.not_to change(ChatPendingAction, :count)
    end

    # NY12 (decided A): a plugin definition's approval_effect is a claim that
    # the tool's only mutation is creating the owner's confirmation card.
    # Nothing checks a bare claim, so it is honoured only when the plugin
    # registers the pending action the tool creates.
    describe "a plugin tool that declares approval_effect" do
      def plugin_descriptor(name)
        Mcp::CoworkerToolCatalog::Descriptor.new(
          tool_name: name, capability: "plugin.write", ungated: false, approval_effect: true,
          tier: :essential, tool: nil, provider: Class.new,
          definition: { name: name, capability: "plugin.write", mutation: true, requestable_roles: [ AgentRole::COWORKER_CHAT ] }
        )
      end

      it "still asks through the generic request when no pending action is registered for the tool" do
        allow(Mcp::CoworkerToolCatalog).to receive(:resolve).and_return(plugin_descriptor("plugin_claims_a_card"))

        expect {
          response = described_class.pending_coworker_approval("plugin_claims_a_card", { chat_session: }, { value: 1 })
          expect(JSON.parse(response.content.first[:text])).to have_key("pending_action_id")
        }.to change(ChatPendingAction, :count).by(1)
      end

      it "leaves the card to the tool when the plugin registers its pending action" do
        descriptor = plugin_descriptor("plugin_with_a_card")
        allow(Mcp::CoworkerToolCatalog).to receive(:resolve).and_return(descriptor)
        allow(PendingActions).to receive(:registered?).and_call_original
        allow(PendingActions).to receive(:registered?).with("plugin_with_a_card").and_return(true)
        allow(PendingActions).to receive(:owning_plugin).and_call_original
        allow(PendingActions).to receive(:owning_plugin).with("plugin_with_a_card").and_return("card_plugin")
        allow(Syrus::PluginRegistry).to receive(:plugin_name_for).and_call_original
        allow(Syrus::PluginRegistry).to receive(:plugin_name_for).with(descriptor.provider).and_return("card_plugin")

        expect {
          expect(described_class.pending_coworker_approval("plugin_with_a_card", { chat_session: }, { value: 1 })).to be_nil
        }.not_to change(ChatPendingAction, :count)
      end
    end

    # Regression: the claim was backed by any pending action registered under
    # the tool's name. A plugin tool named after core's approve_job card (or
    # another plugin's card) skipped the owner's generic request with no card
    # of its own. The card must be the tool's own plugin's.
    describe "a plugin tool named after a card it does not own" do
      def foreign_descriptor(name)
        Mcp::CoworkerToolCatalog::Descriptor.new(
          tool_name: name, capability: "plugin.write", ungated: false, approval_effect: true,
          tier: :essential, tool: nil, provider: Class.new,
          definition: { name: name, capability: "plugin.write", mutation: true, requestable_roles: [ AgentRole::COWORKER_CHAT ] }
        )
      end

      it "still asks through the generic request when the card is core's" do
        expect(PendingActions.registered?("approve_job")).to be(true)
        allow(Mcp::CoworkerToolCatalog).to receive(:resolve).and_return(foreign_descriptor("approve_job"))

        expect {
          response = described_class.pending_coworker_approval("approve_job", { chat_session: }, { value: 1 })
          expect(JSON.parse(response.content.first[:text])).to have_key("pending_action_id")
        }.to change(ChatPendingAction, :count).by(1)
      end

      it "still asks through the generic request when the card is another plugin's" do
        descriptor = foreign_descriptor("borrowed_card")
        allow(Mcp::CoworkerToolCatalog).to receive(:resolve).and_return(descriptor)
        allow(PendingActions).to receive(:registered?).and_call_original
        allow(PendingActions).to receive(:registered?).with("borrowed_card").and_return(true)
        allow(PendingActions).to receive(:owning_plugin).and_call_original
        allow(PendingActions).to receive(:owning_plugin).with("borrowed_card").and_return("card_plugin")
        allow(Syrus::PluginRegistry).to receive(:plugin_name_for).and_call_original
        allow(Syrus::PluginRegistry).to receive(:plugin_name_for).with(descriptor.provider).and_return("other_plugin")

        expect {
          described_class.pending_coworker_approval("borrowed_card", { chat_session: }, { value: 1 })
        }.to change(ChatPendingAction, :count).by(1)
      end
    end

    it "fails closed when a core registry entry has no permission descriptor" do
      allow(McpToolRegistry).to receive(:entries).and_call_original
      allow(McpToolRegistry).to receive(:entries).with(surface: :coworker)
        .and_return([ Struct.new(:tool, :descriptor).new(coworker_tool, nil) ])

      expect {
        described_class.pending_coworker_approval(coworker_tool, { chat_session: }, { query: "customers" })
      }.to raise_error(described_class::AuthorizationError)
    end

    it "adapts plugin tool definitions into permission descriptors" do
      plugin_descriptor = Mcp::CoworkerToolCatalog::Descriptor.new(
        tool_name: "plugin_read", capability: "plugin.read", ungated: false,
        tier: :essential, tool: nil, provider: Class.new,
        definition: {
          name: "plugin_read", capability: "plugin.read", mutation: true,
          requestable_roles: [ AgentRole::COWORKER_CHAT ]
        }
      )
      allow(Mcp::CoworkerToolCatalog).to receive(:resolve).and_return(plugin_descriptor)

      response = described_class.pending_coworker_approval(
        "plugin_read", { chat_session: }, { query: "customers" }
      )
      request = ChatPendingAction.find(JSON.parse(response.content.first[:text]).fetch("pending_action_id"))

      expect(request.authorization_items.find_by(kind: "operation")).to have_attributes(
        capability: "plugin.read", operation: "plugin.read/plugin_read"
      )
    end
  end

  describe ".pending_actor_approval" do
    it "creates a redacted resumable request for an ordinary chat actor" do
      actor_tool = Class.new(MCP::Tool) do
        tool_name "send_external_message"
        input_schema(properties: { body: { type: "string" }, token: { type: "string" } })
      end
      generated = Permissions::CapabilityDescriptorAdapter.for_registry_entry(
        tool_name: "send_external_message", capability: "communication.chat", mutation: true,
        required_roles: [ AgentRole::CHAT_PLANNER ]
      )
      descriptor = Permissions::CapabilityDescriptor.new(**generated.to_h.merge(
        defaults: { AgentRole::CHAT_PLANNER => :ask },
        maximum_autonomy: :permanent,
        authority_durations: Permissions::CapabilityDescriptor::AUTHORITY_DURATIONS,
        redactor: ->(arguments) { arguments.merge(token: "[REDACTED]") }
      ))
      entry = Struct.new(:tool, :descriptor, :ungated).new(actor_tool, descriptor, false)
      allow(McpToolRegistry).to receive(:entry_for).and_call_original
      allow(McpToolRegistry).to receive(:entry_for).with(actor_tool).and_return(entry)
      allow(McpToolRegistry).to receive(:entries).and_call_original
      allow(McpToolRegistry).to receive(:entries).with(surface: :chat).and_return([ entry ])
      # Approval rebuilds the actor's current tool surface instead of trusting
      # the request, so the fake tool has to be offered by it.
      allow(Mcp::Sidecar).to receive(:chat_tools).and_return([ actor_tool ])
      allow(Permissions::Catalog).to receive(:find!).and_return(descriptor)

      response = described_class.pending_actor_approval(
        actor_tool, { chat_session: }, { body: "hello", token: "secret" }
      )
      payload = JSON.parse(response.content.first[:text])
      request = ChatPendingAction.find(payload.fetch("pending_action_id"))
      expect(payload).not_to have_key("authorization_request_id")

      expect(request).to have_attributes(
        subject: user, origin: chat_session, runtime_role: AgentRole::CHAT_PLANNER,
        checkpoint_state: "waiting", action: "authorized_tool_call"
      )
      expect(PendingActions.for(request.action)).to eq(PendingActions::AuthorizedToolCall)
      expect(request.payload.fetch("tool_set_bundle")).to eq("collaboration@v1")
      expect(request.authorization_items.sole.normalized_arguments)
        .to eq("body" => "hello", "token" => "[REDACTED]")
      expect(request.authorization_items.sole.requested_durations)
        .to eq(%w[invocation chat_session permanent])
      expect(payload).to include(
        "requested_durations" => %w[invocation chat_session permanent],
        "tool_set_bundle" => "collaboration@v1"
      )

      item = request.authorization_items.sole
      # The card offers every safe combination of how long and how broadly;
      # this call names no resource, so the narrowest breadth is the tool.
      options = Permissions::SmartDecision.new(request:, item:, user:).options
      expect(options.map { |option| [ option[:breadth], option[:duration] ] }).to include(
        [ "tool", "chat_session" ], [ "tool", "permanent" ], [ "family", "permanent" ]
      )
      expect(options.map { |option| option[:breadth] }.uniq).to eq(%w[tool family])

      preview = Permissions::RuleDraft.from_request_item(
        user:, request:, item:, duration: "chat_session"
      ).preview

      expect {
        Permissions::CoworkerAuthorizationDecision.new(request:, item:, user:).call(
          decision: "approved", smart: { duration: "chat_session", digest: preview.digest }
        )
      }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(request.id)
      expect(item.reload.resulting_authority).to have_attributes(
        duration_kind: "chat_session", chat_session_id: chat_session.id
      )
      expect(item.authorized_invocation).to have_attributes(
        state: "issued", tool_name: "send_external_message"
      )
    end

    it "never creates a request for an essential tool, but still audits it" do
      allow(OperationalLogging).to receive(:ingest).and_call_original

      expect {
        expect(described_class.pending_actor_approval(Mcp::Tools::AskUserQuestionTool, { chat_session: }, { prompt: "Continue?" })).to be_nil
      }.not_to change(ChatPendingAction, :count)
      expect(OperationalLogging).to have_received(:ingest).with(hash_including(
        source: Permissions::DecisionAudit::LOG_SOURCE,
        context: hash_including(policy: :allow, operation: a_string_including("ask_user_question"))
      )).at_least(:once)
    end

    it "executes benign defaults without creating an approval" do
      actor_tool = Class.new(MCP::Tool) { tool_name "read_visible_context" }
      descriptor = Permissions::CapabilityDescriptorAdapter.for_registry_entry(
        tool_name: "read_visible_context", capability: "knowledge.read", mutation: false,
        required_roles: [ AgentRole::CHAT_PLANNER ]
      )
      entry = Struct.new(:descriptor, :ungated).new(descriptor, false)
      allow(McpToolRegistry).to receive(:entry_for).and_call_original
      allow(McpToolRegistry).to receive(:entry_for).with(actor_tool).and_return(entry)

      expect {
        expect(described_class.pending_actor_approval(actor_tool, { chat_session: }, {})).to be_nil
      }.not_to change(ChatPendingAction, :count)
    end

    it "returns a completed identical invocation result instead of authorizing a second execution" do
      actor_tool = Class.new(MCP::Tool) { tool_name "send_external_message" }
      descriptor = Permissions::CapabilityDescriptorAdapter.for_registry_entry(
        tool_name: "send_external_message", capability: "communication.chat", mutation: true,
        required_roles: [ AgentRole::CHAT_PLANNER ]
      )
      entry = Struct.new(:descriptor, :ungated).new(descriptor, false)
      allow(McpToolRegistry).to receive(:entry_for).and_call_original
      allow(McpToolRegistry).to receive(:entry_for).with(actor_tool).and_return(entry)
      descriptor = Permissions::CapabilityDescriptor.new(**descriptor.to_h.merge(
        defaults: { AgentRole::CHAT_PLANNER => :ask }, reuse_completed_result: true
      ))
      entry.descriptor = descriptor
      first = described_class.pending_actor_approval(actor_tool, { chat_session: }, { body: "hello" })
      request = ChatPendingAction.find(JSON.parse(first.content.sole[:text]).fetch("pending_action_id"))
      request.update!(state: "confirmed", confirmed_at: Time.current, payload: request.payload.merge("tool_result" => '{"ok":true}'))
      server_context = { chat_session: }

      response = described_class.pending_actor_approval(actor_tool, server_context, { body: "hello" })

      expect(response.content.sole[:text]).to eq('{"ok":true}')
      expect(server_context).not_to include(:permission_authorization)
    end

    it "keeps a tool's existing pending-action confirmation as its only approval boundary" do
      actor_tool = Mcp::Tools::CancelJobTool

      expect { expect(described_class.pending_actor_approval(actor_tool, { chat_session: }, { job_id: 7 })).to be_nil }
        .not_to change(ChatPendingAction, :count)
    end

    # A deny rule on a pending-action tool used to be skipped with the
    # redundant ask, so the card was still created and the user could confirm
    # what their own rule forbids (formal/SyrusModel/AskNeverApproves.lean).
    it "still refuses a pending-action tool that a deny rule covers" do
      entry = McpToolRegistry.entries(surface: :chat).find { |candidate| candidate.tool_name == "override_job_planned_execution" }
      descriptor = entry.descriptor
      job = Factories.job_record(user:, repository:)
      arguments = { job_id: job.id }
      gate = -> { described_class.pending_actor_approval(entry.tool, { chat_session: }, arguments) }
      expect(gate.call).to be_nil

      PermissionRule.create!(
        owner_user: user, created_by_user: user, updated_by_user: user, subject_selector_type: "interactive_chat",
        subject_role_keys: [], capability: descriptor.capability, operation: descriptor.operation,
        resource_type: descriptor.resource_scope.type.to_s, resource_scope: {}, constraints: {}, policy: "deny",
        policy_layer: "instance", source: "operator", provenance: {}, delegable: true
      )

      expect { gate.call }.to raise_error(described_class::AuthorizationError)
      expect(ChatPendingAction.count).to eq(0)
    end

    it "fails a denied ordinary chat invocation closed with the policy explanation" do
      actor_tool = Class.new(MCP::Tool) { tool_name "send_external_message" }
      generated = Permissions::CapabilityDescriptorAdapter.for_registry_entry(
        tool_name: "send_external_message", capability: "communication.chat", mutation: true,
        required_roles: [ AgentRole::CHAT_PLANNER ]
      )
      descriptor = Permissions::CapabilityDescriptor.new(**generated.to_h.merge(
        defaults: { AgentRole::CHAT_PLANNER => :deny }
      ))
      entry = Struct.new(:descriptor, :ungated).new(descriptor, false)
      allow(McpToolRegistry).to receive(:entry_for).and_call_original
      allow(McpToolRegistry).to receive(:entry_for).with(actor_tool).and_return(entry)

      server = MCP::Server.new(
        name: "syrus-chat-sidecar", tools: [ Mcp::Sidecar.authorize_tool(actor_tool) ],
        server_context: { chat_session: }
      )
      raw = server.handle_json({
        jsonrpc: "2.0", id: 1, method: "tools/call",
        params: { name: "send_external_message", arguments: {} }
      }.to_json)
      payload = JSON.parse(JSON.parse(raw).dig("result", "content", 0, "text"))

      expect(payload).to eq(
        "error" => "not_authorized", "reason" => "permission policy denies this operation"
      )
      expect(ChatPendingAction.where(action: "authorized_tool_call")).to be_empty
    end
  end

  it "routes scheduled tool calls through the shared authorization request" do
    job = Factories.job_record(user:, repository:, kind: "cron", scheduled_task_id: 41, issue_number: nil)
    run = Factories.run(job:, user:)
    descriptor = Permissions::CapabilityDescriptorAdapter.for_registry_entry(
      tool_name: "write_external_record", capability: "records.write", mutation: true,
      required_roles: [ McpToolContext.from_run(run).role ]
    )
    scheduled_tool = Class.new(MCP::Tool) do
      tool_name "write_external_record"
      input_schema(properties: { record_id: { type: "integer" } })

      class << self
        attr_accessor :invoked

        def call(record_id:, server_context:)
          self.invoked = true
          Mcp::Tools.success(record_id:)
        end
      end
    end
    scheduled_tool.define_singleton_method(:capability_descriptor) { descriptor }

    response = Mcp::Sidecar.authorize_tool(scheduled_tool).call(record_id: 7, server_context: { run_id: run.id })
    payload = JSON.parse(response.content.first.fetch(:text), symbolize_names: true)

    expect(payload).to include(authorization_status: "created", gated_operation_skipped: false)
    expect(scheduled_tool.invoked).to be_nil
    expect(payload).not_to have_key(:authorization_request_id)
    expect(job.reload.related_authorization_requests.pluck(:id)).to contain_exactly(payload.fetch(:pending_action_id))
  end
end
