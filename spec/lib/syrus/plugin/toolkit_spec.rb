# frozen_string_literal: true

require "rails_helper"

RSpec.describe Syrus::Plugin::Toolkit, :reset_plugin_registry do
  let(:discovery_context) { Syrus::Plugin::Context::ToolkitDiscoveryContext.new }

  before { described_class.restore_definition! }

  it "defines the toolkit family contracts and legacy mappings" do
    definition = Syrus::Plugin::Family.fetch(:toolkit)

    expect(definition.capabilities.keys).to include(*%i[workflow_tools chat_tools permissions run_context credential_probes secret_extractors])
    expect(definition.legacy_mappings.keys).to include(*%i[mcp_tool_set chat_mcp_tool_set permission_provider mcp_run_context_contributor])
  end

  it "adapts legacy-only registrations into family dispatch" do
    tool_set = Class.new do
      include Syrus::Plugin::McpToolSet
    end
    Syrus::PluginRegistry.register(
      default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "legacy_tools", version: "1", provides: { mcp_tool_set: tool_set }
    )

    expect(Syrus::Plugin::Dispatch.call(:toolkit, :workflow_tools, discovery_context)).to include(tool_set)
  end

  it "exposes family-only registrations through the legacy bridge" do
    stub_const("ToolkitFamilyOnlyToolSet", Class.new do
      def self.tool_definitions = []
    end)
    stub_const("ToolkitFamilyOnlyProvider", described_class.provider(
      key: "family", display_name: "Family", workflow_tools: "ToolkitFamilyOnlyToolSet"
    ))
    Syrus::PluginRegistry.register(
      default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "family_tools", version: "1", provides: {},
      family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
        family: :toolkit, provider: "ToolkitFamilyOnlyProvider", implements: %i[workflow_tools]
      ) ]
    )

    provider = Syrus::PluginRegistry.providers_for(:mcp_tool_set).find do |candidate|
      candidate.is_a?(Syrus::Plugin::LegacyBridge::Provider) && candidate.tool_definitions == []
    end
    expect(provider).not_to be_nil
    expect(provider.tool_definitions).to eq([])
  end

  it "reports doubled legacy and family registration" do
    stub_const("ToolkitDoubledToolSet", Class.new do
      include Syrus::Plugin::McpToolSet
    end)
    stub_const("ToolkitDoubledProvider", described_class.provider(
      key: "doubled", display_name: "Doubled", workflow_tools: "ToolkitDoubledToolSet"
    ))
    Syrus::PluginRegistry.register(
      default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "doubled", version: "1", provides: { mcp_tool_set: ToolkitDoubledToolSet },
      family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
        family: :toolkit, provider: "ToolkitDoubledProvider", implements: %i[workflow_tools]
      ) ]
    )

    expect(Syrus::PluginRegistry.legacy_bridge_duplicate_registrations.map(&:extension_point)).to include(:mcp_tool_set)
  end

  it "preserves legacy chat tool sets in manifest-level inventory" do
    tool_set = Class.new do
      include Syrus::Plugin::ChatMcpToolSet
    end
    manifest = Syrus::Plugin::Manifest.new(
      default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "legacy_chat_tools", version: "1", provides: { chat_mcp_tool_set: tool_set }, metadata: {}
    )

    expect(described_class.chat_tool_set_for(manifest)).to eq([ tool_set ])
  end

  it "skips a failing tool provider and returns the remaining tool sets" do
    failing = Class.new do
      def self.key = "failing"
      def self.display_name = "Failing"
      def self.workflow_tools(_context) = raise("broken discovery")
    end
    healthy_tool_set = Class.new
    healthy = described_class.provider(
      key: "healthy", display_name: "Healthy", workflow_tools: healthy_tool_set.name
    )
    allow(healthy).to receive(:workflow_tools).and_return(healthy_tool_set)
    references = [ failing, healthy ].map.with_index do |provider, index|
      name = "ToolkitDiscoveryProvider#{index}"
      stub_const(name, provider)
      Syrus::Plugin::CapabilityProvider.new(
        plugin_name: "fixture", family: :toolkit, capability: :workflow_tools, provider_name: name, key: nil, priority: index
      )
    end
    allow(Syrus::PluginRegistry).to receive(:capability_providers).and_call_original
    allow(Syrus::PluginRegistry).to receive(:capability_providers)
      .with(:toolkit, :workflow_tools).and_return(references)

    expect(Syrus::Plugin::Dispatch.call(:toolkit, :workflow_tools, discovery_context)).to eq([ healthy_tool_set ])
  end

  it "preserves non-empty run-context hashes through dispatch and runtime assembly" do
    attributes = { chat_session: Object.new, granted_capabilities: [ "code.read" ] }
    contributor = Class.new do
      define_singleton_method(:context_attributes) { |**| attributes }
    end
    stub_const("ToolkitRunContextContributor", contributor)
    stub_const("ToolkitRunContextProvider", described_class.provider(
      key: "run_context", display_name: "Run context", run_context: "ToolkitRunContextContributor"
    ))
    Syrus::PluginRegistry.register(
      default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "run_context", version: "1", provides: {},
      family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
        family: :toolkit, provider: "ToolkitRunContextProvider", provisional: %i[run_context]
      ) ]
    )

    run = Factories.run
    expect(described_class.run_context_attributes(run:, role: AgentRole::COWORKER)).to eq([ attributes ])
    expect(McpToolContext.from_run(run)).to have_attributes(attributes)
  end

  it "attributes implementation failures to the declaring toolkit plugin" do
    permission_provider = Class.new do
      def self.permission_authorization_adapters = raise("inventory unavailable")
    end
    stub_const("ToolkitFailingPermissionProvider", permission_provider)
    stub_const("ToolkitFailingProvider", described_class.provider(
      key: "failing", display_name: "Failing", permissions: "ToolkitFailingPermissionProvider"
    ))
    Syrus::PluginRegistry.register(
      default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "failing_toolkit", version: "1", provides: {},
      family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
        family: :toolkit, provider: "ToolkitFailingProvider", implements: %i[permissions]
      ) ]
    )
    health = Syrus::PluginRuntimeHealth.new
    Syrus::PluginInvocation.runtime_health = health
    allow(Rails.logger).to receive(:warn)

    expect(Permissions::AuthorizationAdapters.resolve("missing.action")).to be_nil
    expect(health.failures(plugin: "failing_toolkit").sole).to have_attributes(
      extension_point: "toolkit", operation: "permission_authorization_adapters"
    )
    expect(health.failures(plugin: "ToolkitFailingPermissionProvider")).to be_empty
  ensure
    Syrus::PluginInvocation.runtime_health = Syrus::PluginRuntimeHealth.new
  end

  it "isolates broken family ownership probes from unrelated plugin invocations" do
    broken_family_provider = Class.new do
      def self.key = "broken"
      def self.display_name = "Broken"
      def self.permissions(_context) = nil
      def self.owns_implementation?(_candidate) = raise(LoadError, "broken ownership probe")
    end
    healthy_provider = Class.new do
      include Syrus::Plugin::Callbacks
    end
    stub_const("ToolkitBrokenOwnershipProvider", broken_family_provider)
    stub_const("ToolkitHealthyCallbackProvider", healthy_provider)
    Syrus::PluginRegistry.register(
      default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "broken_ownership", version: "1", provides: {},
      family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
        family: :toolkit, provider: "ToolkitBrokenOwnershipProvider", implements: %i[permissions]
      ) ]
    )
    Syrus::PluginRegistry.register(
      default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "healthy_callbacks", version: "1", provides: { callbacks: healthy_provider }
    )
    health = Syrus::PluginRuntimeHealth.new
    Syrus::PluginInvocation.runtime_health = health

    result = Syrus::PluginInvocation.call(
      extension_point: :callbacks, provider: healthy_provider, operation: :healthy, on_decline: nil
    ) { :invoked }

    expect(result).to eq(:invoked)
    expect(health.failures).to be_empty
  ensure
    Syrus::PluginInvocation.runtime_health = Syrus::PluginRuntimeHealth.new
  end
end
