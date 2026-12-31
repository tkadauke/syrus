require "rails_helper"

RSpec.describe Permissions::AuthorizationAdapters do
  it "keeps the core decision engine independent of plugin decision classes" do
    expect(Permissions::AuthorizationDecision.superclass).to eq(Object)
  end

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:session) { ChatSession.create!(user:, repository:) }
  let(:role) { AgentRole::CHAT_PLANNER }
  let(:descriptor) do
    Permissions::CapabilityDescriptorAdapter.for_registry_entry(
      tool_name: "read_custom_data", capability: "custom.read", mutation: true, required_roles: [ role ]
    )
  end
  let(:adapter) do
    value = descriptor
    Class.new do
      define_singleton_method(:permission_descriptor) { |_request| value }
      def self.subject_selector(request) = [ "agent", request.subject_id.to_s ]
    end
  end

  let(:provider) do
    Class.new do
      class << self
        attr_accessor :adapter
        def permission_authorization_adapters = { "synthetic.records" => adapter, "authorized_tool_call" => adapter }
      end
    end.tap { |value| value.adapter = adapter }
  end

  it "resolves adapters only from the registry's active provider set" do
    allow(Syrus::Plugin::Toolkit).to receive(:permission_providers).and_return([ provider ])
    expect(described_class.resolve("synthetic.records")).to equal(adapter)

    # Disabled and unhealthy plugins are omitted by PluginRegistry. Resolution
    # therefore fails closed without core knowing why a provider is absent.
    allow(Syrus::Plugin::Toolkit).to receive(:permission_providers).and_return([])
    expect(described_class.resolve("synthetic.records")).to be_nil
  end

  it "rejects ambiguous action ownership" do
    allow(Syrus::Plugin::Toolkit).to receive(:permission_providers).and_return([ provider, provider ])

    expect { described_class.resolve("synthetic.records") }
      .to raise_error(described_class::DuplicateAction)
  end

  it "ignores a provider whose adapter inventory is unavailable" do
    unavailable_provider = Class.new do
      def self.permission_authorization_adapters = raise("unavailable")
    end
    allow(Syrus::Plugin::Toolkit).to receive(:permission_providers)
      .and_return([ unavailable_provider, provider ])

    allow(Rails.logger).to receive(:warn).and_call_original
    expect(described_class.resolve("synthetic.records")).to equal(adapter)
    expect(Rails.logger).to have_received(:warn).with(a_string_including("RuntimeError", "unavailable"))
  end

  def approve_operation
    request = ChatPendingAction.create_or_find_authorization_request!(
      user:, repository:, origin: session, chat_session: session, subject: user, runtime_role: role,
      action: "authorized_tool_call", purpose: "Read records", deduplication_key: "custom-read",
      payload: { "tool_name" => "read_custom_data", "arguments" => {} }
    )
    item = request.authorization_items.create!(
      kind: "operation", capability: "custom.read", operation: "read_custom_data", operation_version: 1,
      resource_type: "none", resource_scope: {}, normalized_arguments: {}, invocation_fingerprint: "custom-read",
      effects: [ "internal_write" ], policy_chain: [], decisive_rule: {}, requested_durations: %w[invocation]
    )
    Permissions::AuthorizationDecision.new(request:, item:, user:).call(decision: "approved")
    item.reload.authorized_invocation.authority
  end

  it "lets the generic decision resolve plugin-owned descriptor and subject policy" do
    allow(Syrus::Plugin::Toolkit).to receive(:permission_providers).and_return([ provider ])

    expect(approve_operation).to have_attributes(
      operation: descriptor.operation, subject_selector_type: "agent", subject_selector_id: user.id.to_s
    )
  end

  context "for a coworker" do
    let(:role) { AgentRole::COWORKER_CHAT }

    it "preserves coworker descriptor resolution when no plugin adapter matches" do
      tool = Class.new
      catalog_entry = Mcp::CoworkerToolCatalog::Descriptor.new(
        tool_name: "read_custom_data", capability: "custom.read", ungated: false,
        tier: :essential, tool:, provider: nil
      )
      allow(Syrus::Plugin::Toolkit).to receive(:permission_providers).and_return([])
      allow(Mcp::CoworkerToolCatalog).to receive(:resolve).and_call_original
      allow(Mcp::CoworkerToolCatalog).to receive(:resolve).with("read_custom_data", chat_session: session).and_return(catalog_entry)
      allow(McpToolRegistry).to receive(:entries).and_call_original
      allow(McpToolRegistry).to receive(:entries).with(surface: :coworker)
        .and_return([ Struct.new(:tool, :descriptor).new(tool, descriptor) ])

      expect(approve_operation).to have_attributes(operation: descriptor.operation)
    end
  end
end
