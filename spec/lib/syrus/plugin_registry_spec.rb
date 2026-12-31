require "rails_helper"

RSpec.describe Syrus::PluginRegistry, :reset_plugin_registry do
  around do |ex|
    described_class.reset!
    Syrus::Plugin::EffectRegistry.reset!
    ex.run
    described_class.reset!
    Syrus::Plugin::EffectRegistry.reset!
  end

  let(:agent_provider_class) do
    Class.new { include Syrus::Plugin::AgentProvider }
  end

  let(:mcp_tool_set_class) do
    Class.new { include Syrus::Plugin::McpToolSet }
  end

  let(:chat_provider_class) do
    Class.new { include Syrus::Plugin::ChatProvider }
  end

  let(:input_source_class) do
    Class.new { include Syrus::Plugin::InputSource }
  end

  describe "release posture" do
    let(:posture) { { default_enabled: false, disableable: true, experimental: false, requires_syrus: nil } }

    it "requires every release-posture keyword" do
      posture.each_key do |key|
        expect { described_class.register(name: "incomplete", version: "1.0.0", **posture.except(key)) }
          .to raise_error(ArgumentError), "expected missing #{key} to be rejected"
      end
    end

    it "accepts explicit false values and an unbounded compatibility declaration" do
      described_class.register(
        name: "explicit",
        version: "1.0.0",
        default_enabled: false,
        disableable: false,
        experimental: false,
        requires_syrus: nil
      )

      expect(described_class.all_plugins.first).to have_attributes(
        default_enabled: false,
        disableable: false,
        experimental: false,
        requires_syrus: nil
      )
    end

    it "does not replace an explicit unbounded declaration with earlier metadata" do
      posture = { default_enabled: true, disableable: true, experimental: false }
      described_class.register(name: "explicit", version: "1.0.0", requires_syrus: ">= 1.0", **posture)
      described_class.register(name: "explicit", version: "1.0.0", requires_syrus: nil, **posture)

      expect(described_class.all_plugins.first.requires_syrus).to be_nil
    end

    it "rejects non-boolean release flags" do
      expect do
        described_class.register(
          name: "invalid", version: "1.0.0", default_enabled: nil,
          disableable: true, experimental: false, requires_syrus: nil
        )
      end.to raise_error(described_class::RegistrationError)
    end

    it "requires the same metadata when constructing a manifest directly" do
      posture.each_key do |key|
        expect { Syrus::Plugin::Manifest.new(name: "incomplete", version: "1.0.0", **posture.except(key)) }
          .to raise_error(ArgumentError), "expected missing #{key} to be rejected"
      end
    end
  end

  describe "CLI command declarations" do
    let(:valid_command) do
      {
        path: %w[docs list], summary: "List documents", handler: "Example::DocsCommand",
        arguments: [ { name: "query", type: "string" } ],
        flags: [ { name: "limit", type: "integer", default: 20 } ]
      }
    end

    it "stores a valid declaration without resolving its handler" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "cli_plugin", version: "1.0.0", cli_commands: [ valid_command ])

      command = described_class.all_plugins.find { |plugin| plugin.name == "cli_plugin" }.cli_commands.first
      expect(command.catalog_payload).to include(plugin: "cli_plugin", path: %w[docs list], summary: "List documents")
      expect(described_class.health.status("cli_plugin")).to be_ok
    end

    it "reports a missing handler as degraded plugin health without raising" do
      expect do
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "cli_plugin", version: "1.0.0", cli_commands: [ valid_command.except(:handler) ])
      end.not_to raise_error

      expect(described_class.health.status("cli_plugin")).to have_attributes(state: :degraded, reasons: include("CLI command handler is required"))
    end

    it "reports duplicate command paths as degraded plugin health" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "cli_plugin", version: "1.0.0", cli_commands: [ valid_command, valid_command ])

      expect(described_class.health.status("cli_plugin").reasons).to include("duplicate CLI command path: docs list")
    end

    it "reports an unsupported flag type as degraded plugin health" do
      invalid = valid_command.merge(flags: [ { name: "limit", type: "float" } ])
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "cli_plugin", version: "1.0.0", cli_commands: [ invalid ])

      expect(described_class.health.status("cli_plugin").reasons).to include("unsupported CLI command type: float")
    end
  end

  it "records a host-surface scan without replacing manifest registration" do
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "external", version: "1.0.0", external: true, custom: "value")
    scan = Syrus::PluginHostSurface::Scanner::Result.new(
      public: [], unlisted: [], dynamic: [], minimum_syrus_version: nil, content_hash: "clean", error: nil
    )

    described_class.record_host_surface_scan("external", scan)

    manifest = described_class.all_plugins.find { |plugin| plugin.name == "external" }
    expect(manifest.metadata).to include(custom: "value", plugin_host_surface_scan: scan)
  end

  let(:test_result_parser_class) do
    Class.new { include TestInsights::Parser }
  end

  let(:preview_provider_class) do
    Class.new { include Syrus::Plugin::PreviewProvider }
  end

  let(:admin_page_class) do
    Class.new { include Syrus::Plugin::AdminPage }
  end

  let(:sidebar_page_class) do
    Class.new { include Syrus::Plugin::SidebarPage }
  end

  let(:chat_mcp_tool_set_class) do
    Class.new { include Syrus::Plugin::ChatMcpToolSet }
  end

  let(:permission_provider_class) do
    Class.new { include Syrus::Plugin::PermissionProvider }
  end

  let(:source_control_provider_class) do
    Class.new { include Syrus::Plugin::SourceControlProvider }
  end

  let(:artifact_renderer_class) do
    Class.new { include Syrus::Plugin::ArtifactRenderer }
  end

  let(:platform_delivery_class) do
    Class.new do
      include Syrus::Plugin::PlatformDelivery
      def self.platform_key = "discord"
      def deliver(message:, platform_identity:) = nil
    end
  end

  let(:workspace_tab_class) do
    Class.new { include Syrus::Plugin::WorkspaceTab }
  end

  let(:speech_to_text_provider_class) do
    Class.new { include Syrus::Plugin::SpeechToTextProvider }
  end

  let(:execution_backend_class) do
    Class.new(Execution::Backend) { include Syrus::Plugin::ExecutionBackend }
  end

  let(:slug_type_class) do
    Class.new do
      include Syrus::Plugin::SlugType

      def self.prefix = "THING"
      def self.display_label = "Thing"
      def self.record_for(_id, user:) = nil
      def self.web_path(record) = "/things/#{record.id}"
    end
  end

  describe "EXTENSION_POINTS" do
    it "includes core service and policy extension points" do
      expect(described_class::EXTENSION_POINTS).to include(
        :chat_provider,
        :mentionable,
        :chat_identity_provider
      )
    end

    it "includes :preview_provider" do
      expect(described_class::EXTENSION_POINTS).to include(:preview_provider)
    end

    it "includes :admin_page and :chat_mcp_tool_set" do
      expect(described_class::EXTENSION_POINTS).to include(:admin_page, :chat_mcp_tool_set)
    end

    it "includes :permission_provider" do
      expect(described_class::EXTENSION_POINTS).to include(:permission_provider)
    end

    it "includes the chat turn finalization hook" do
      expect(described_class::EXTENSION_POINTS).to include(:chat_turn_lifecycle, :chat_turn_finalizer)
    end

    it "includes :source_control_provider" do
      expect(described_class::EXTENSION_POINTS).to include(:source_control_provider)
    end

    it "includes :speech_to_text_provider" do
      expect(described_class::EXTENSION_POINTS).to include(:speech_to_text_provider)
    end

    it "includes :artifact_renderer" do
      expect(described_class::EXTENSION_POINTS).to include(:artifact_renderer)
    end

    it "includes :callbacks" do
      expect(described_class::EXTENSION_POINTS).to include(:callbacks)
    end

    it "includes :platform_delivery" do
      expect(described_class::EXTENSION_POINTS).to include(:platform_delivery)
    end

    it "does not expose migrated Ecosystem points" do
      expect(described_class::EXTENSION_POINTS & Syrus::Plugin::Ecosystem::DEFINITION.unmapped_legacy_points).to be_empty
    end

    it "includes :purge_contributor" do
      expect(described_class::EXTENSION_POINTS).to include(:purge_contributor)
    end

    it "includes :repository_content_provider" do
      expect(described_class::EXTENSION_POINTS).to include(:repository_content_provider)
    end

    it "includes :execution_backend" do
      expect(described_class::EXTENSION_POINTS).to include(:execution_backend)
    end

    it "includes :workflow_artifact_contributor" do
      expect(described_class::EXTENSION_POINTS).to include(:workflow_artifact_contributor)
    end

    it "includes :workspace_tab" do
      expect(described_class::EXTENSION_POINTS).to include(:workspace_tab)
    end

    it "includes :workspace_git_transport" do
      expect(described_class::EXTENSION_POINTS).to include(:workspace_git_transport)
    end

    it "includes :slug_type" do
      expect(described_class::EXTENSION_POINTS).to include(:slug_type)
    end

    it "is frozen" do
      expect(described_class::EXTENSION_POINTS).to be_frozen
    end

    it "declares the workflow kernel's federated composition points" do
      expect(described_class.hosted_extension_points).to include(
        "workflow:judge", "workflow:post_implementation", "workflow:post_pr"
      )
    end
  end

  describe "Syrus::Plugin::RepositoryFilter" do
    it "requires providers to implement .apply" do
      provider = Class.new { include Syrus::Plugin::RepositoryFilter }

      expect { provider.apply(scope: Repository.all, user: Factories.user) }
        .to raise_error(NotImplementedError)
    end
  end

  describe "INTERFACE_FOR" do
    it "maps :chat_provider to Syrus::Plugin::ChatProvider" do
      expect(described_class::INTERFACE_FOR[:chat_provider].call).to eq(Syrus::Plugin::ChatProvider)
    end

    it "maps :preview_provider to Syrus::Plugin::PreviewProvider" do
      expect(described_class::INTERFACE_FOR[:preview_provider].call).to eq(Syrus::Plugin::PreviewProvider)
    end

    it "maps UI and chat MCP extension points to their interfaces" do
      expect(described_class::INTERFACE_FOR[:admin_page].call).to eq(Syrus::Plugin::AdminPage)
      expect(described_class::INTERFACE_FOR[:chat_mcp_tool_set].call).to eq(Syrus::Plugin::ChatMcpToolSet)
    end

    it "maps :permission_provider to its interface" do
      expect(described_class::INTERFACE_FOR[:permission_provider].call).to eq(Syrus::Plugin::PermissionProvider)
    end

    it "maps :source_control_provider to Syrus::Plugin::SourceControlProvider" do
      expect(described_class::INTERFACE_FOR[:source_control_provider].call).to eq(Syrus::Plugin::SourceControlProvider)
    end

    it "maps :execution_backend to Syrus::Plugin::ExecutionBackend" do
      expect(described_class::INTERFACE_FOR[:execution_backend].call).to eq(Syrus::Plugin::ExecutionBackend)
    end

    it "maps :workflow_artifact_contributor to its interface" do
      expect(described_class::INTERFACE_FOR[:workflow_artifact_contributor].call).to eq(Syrus::Plugin::WorkflowArtifactContributor)
    end

    it "maps :artifact_renderer to Syrus::Plugin::ArtifactRenderer" do
      expect(described_class::INTERFACE_FOR[:artifact_renderer].call).to eq(Syrus::Plugin::ArtifactRenderer)
    end

    it "maps :callbacks to Syrus::Plugin::Callbacks" do
      expect(described_class::INTERFACE_FOR[:callbacks].call).to eq(Syrus::Plugin::Callbacks)
    end

    it "maps :slug_type to Syrus::Plugin::SlugType" do
      expect(described_class::INTERFACE_FOR[:slug_type].call).to eq(Syrus::Plugin::SlugType)
    end

    it "gives slug type providers the class contract used by the registry" do
      provider = Class.new { include Syrus::Plugin::SlugType }

      expect(provider).to respond_to(:prefix)
      expect(provider).to respond_to(:display_label)
      expect(provider).to respond_to(:parse_id)
      expect(provider).to respond_to(:record_for)
      expect(provider).to respond_to(:web_path)
      expect { provider.prefix }.to raise_error(NotImplementedError)
      expect { provider.display_label }.to raise_error(NotImplementedError)
      expect(provider.copyable?).to eq(true)
      expect(provider.preview_available?).to eq(false)
      expect(provider.linkifies_generated_text?).to eq(true)
    end

    it "gives artifact renderer providers the class contract used by the registry" do
      provider = Class.new { include Syrus::Plugin::ArtifactRenderer }

      expect(provider).to respond_to(:artifact_type)
      expect(provider).to respond_to(:renderer_type)
      expect(provider).to respond_to(:payload_schema)
      expect { provider.artifact_type }.to raise_error(NotImplementedError)
      expect { provider.renderer_type }.to raise_error(NotImplementedError)
      expect(provider.payload_schema).to be_nil
    end

    it "maps :repository_content_provider to Syrus::Plugin::RepositoryContentProvider" do
      expect(described_class::INTERFACE_FOR[:repository_content_provider].call).to eq(Syrus::Plugin::RepositoryContentProvider)
    end

    it "maps :workspace_git_transport to Syrus::Plugin::WorkspaceGitTransport" do
      expect(described_class::INTERFACE_FOR[:workspace_git_transport].call).to eq(Syrus::Plugin::WorkspaceGitTransport)
    end

    it "maps :workspace_tab to Syrus::Plugin::WorkspaceTab" do
      expect(described_class::INTERFACE_FOR[:workspace_tab].call).to eq(Syrus::Plugin::WorkspaceTab)
    end

    it "gives workspace tab providers the class contract used by the registry" do
      provider = Class.new { include Syrus::Plugin::WorkspaceTab }

      expect(provider).to respond_to(:workspace_tabs)
      expect(provider).to respond_to(:available_for?)
      expect { provider.workspace_tabs }.to raise_error(NotImplementedError)
      expect(provider.available_for?(ChatSession.new(user: Factories.user))).to be(true)
    end
  end

  describe ".providers_for" do
    it "returns an empty array when no providers are registered" do
      expect(described_class.providers_for(:callbacks)).to eq([])
    end

    it "returns a copy so callers cannot mutate the internal list" do
      described_class.providers_for(:callbacks) << Class.new { include Syrus::Plugin::Callbacks }
      expect(described_class.providers_for(:callbacks)).to eq([])
    end

    it "returns only classes registered for the requested extension point" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "multi_plugin", version: "1.0.0",
        provides: { agent_provider: agent_provider_class, chat_provider: chat_provider_class, mcp_tool_set: mcp_tool_set_class }
      )

      expect(described_class.providers_for(:agent_provider)).to eq([ agent_provider_class ])
      expect(described_class.providers_for(:chat_provider)).to eq([ chat_provider_class ])
      expect(described_class.providers_for(:mcp_tool_set)).to eq([ mcp_tool_set_class ])
    end

    # A plugin-hosted point resolves only when its host is registered, enabled,
    # and actually declares it — otherwise any "<plugin>:<anything>" would
    # silently resolve and the declared surface would stop meaning anything.
    it "returns providers for a point another plugin hosts" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1.0.0", hosts: [ :thing ])
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "contributor_plugin", version: "1.0.0",
        provides: { "host_plugin:thing" => test_result_parser_class }
      )

      expect(described_class.providers_for("host_plugin:thing")).to eq([ test_result_parser_class ])
    end

    # The same callable rule as every core extension point: enabled is not
    # enough, the plugin must be healthy. A host rejecting a malformed
    # contribution through add_validation_error degrades the contributor, which
    # must then stop contributing (formal/SyrusModel/EffectHealth.lean).
    it "withholds a hosted point's providers from an unhealthy contributor" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1.0.0", hosts: [ :thing ])
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "contributor_plugin", version: "1.0.0",
        provides: { "host_plugin:thing" => test_result_parser_class }
      )
      described_class.add_validation_error("contributor_plugin", "invalid thing")

      expect(described_class.providers_for("host_plugin:thing")).to eq([])
    end

    # Health is kept per registry generation. A contributor degraded after
    # its providers were already looked up has to stop contributing on the
    # next lookup, not whenever something else happens to move the generation.
    it "withholds the providers of a contributor degraded after they were looked up" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1.0.0", hosts: [ :thing ])
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "contributor_plugin", version: "1.0.0",
        provides: { "host_plugin:thing" => test_result_parser_class }
      )
      expect(described_class.providers_for("host_plugin:thing")).to eq([ test_result_parser_class ])

      described_class.add_validation_error("contributor_plugin", "invalid thing")

      expect(described_class.providers_for("host_plugin:thing")).to eq([])
    end

    # A lookup snapshots the registered manifests, then reads plugin records,
    # then works out health. A contributor degraded in between must not have
    # the health that lookup worked out from its older snapshot answer the
    # lookups that come after it.
    it "keeps no health worked out from manifests a concurrent degradation replaced" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1.0.0", hosts: [ :thing ])
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "contributor_plugin", version: "1.0.0",
        provides: { "host_plugin:thing" => test_result_parser_class }
      )
      described_class.clear_plugin_record_cache!
      degraded = false
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        next if degraded || !payload[:sql].to_s.include?("plugin_records")

        degraded = true
        described_class.add_validation_error("contributor_plugin", "invalid thing")
      end
      described_class.providers_for("host_plugin:thing")
      ActiveSupport::Notifications.unsubscribe(subscriber)

      expect(degraded).to be(true)
      expect(described_class.providers_for("host_plugin:thing")).to eq([])
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it "leaves the registry generation alone when a contributor repeats an error it already carries" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "contributor_plugin", version: "1.0.0")
      described_class.add_validation_error("contributor_plugin", "invalid thing")

      expect { described_class.add_validation_error("contributor_plugin", "invalid thing") }
        .not_to change(described_class, :generation)
      expect(described_class.health.status("contributor_plugin").reasons).to eq([ "invalid thing" ])
    end

    it "works out plugin health once for repeated lookups in one generation, and again after it moves" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1.0.0", hosts: [ :thing ])
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "contributor_plugin", version: "1.0.0",
        provides: { "host_plugin:thing" => test_result_parser_class }
      )
      expect(described_class.providers_for("host_plugin:thing")).to eq([ test_result_parser_class ])
      allow(Syrus::PluginHealth).to receive(:new).and_call_original

      3.times { described_class.providers_for("host_plugin:thing") }
      expect(Syrus::PluginHealth).not_to have_received(:new)

      described_class.bump_generation!
      expect(described_class.providers_for("host_plugin:thing")).to eq([ test_result_parser_class ])
      expect(Syrus::PluginHealth).to have_received(:new).once
    end

    it "withholds every provider of a point whose host is unhealthy" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1.0.0", hosts: [ :thing ], depends_on: [ "missing_dependency" ])
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "contributor_plugin", version: "1.0.0",
        provides: { "host_plugin:thing" => test_result_parser_class }
      )

      expect(described_class.providers_for("host_plugin:thing")).to eq([])
    end

    # Plugin-side registries need to know which plugin contributed each entry,
    # and used to read manifests with enabled? alone, skipping health (NY18).
    describe ".providers_with_owner_for" do
      it "pairs each provider with its owning plugin, from healthy enabled contributors only" do
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1.0.0", hosts: [ :thing ])
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "healthy_contributor", version: "1.0.0", provides: { "host_plugin:thing" => test_result_parser_class })
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "broken_contributor", version: "1.0.0", provides: { "host_plugin:thing" => { "key" => "broken" } })
        described_class.add_validation_error("broken_contributor", "invalid thing")

        expect(described_class.providers_with_owner_for("host_plugin:thing")).to eq([ [ "healthy_contributor", test_result_parser_class ] ])
      end

      it "returns nothing while the host is unhealthy" do
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1.0.0", hosts: [ :thing ], depends_on: [ "missing_dependency" ])
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "contributor", version: "1.0.0", provides: { "host_plugin:thing" => test_result_parser_class })

        expect(described_class.providers_with_owner_for("host_plugin:thing")).to eq([])
      end
    end

    it "returns nothing for a point no registered plugin hosts" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "contributor_plugin", version: "1.0.0",
        provides: { "absent_host:thing" => test_result_parser_class }
      )

      expect(described_class.providers_for("absent_host:thing")).to eq([])
    end

    it "returns nothing for a point its host does not declare" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1.0.0", hosts: [ :thing ])
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "contributor_plugin", version: "1.0.0",
        provides: { "host_plugin:undeclared" => test_result_parser_class }
      )

      expect(described_class.providers_for("host_plugin:undeclared")).to eq([])
    end

    it "returns preview providers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "preview_plugin", version: "1.0.0",
        provides: { preview_provider: preview_provider_class }
      )

      expect(described_class.providers_for(:preview_provider)).to eq([ preview_provider_class ])
    end

    it "returns slug type providers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "slug_plugin", version: "1.0.0",
        provides: { slug_type: slug_type_class }
      )

      expect(described_class.providers_for(:slug_type)).to eq([ slug_type_class ])
    end

    it "returns admin page and chat MCP providers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "ui_plugin", version: "1.0.0",
        provides: { admin_page: admin_page_class, chat_mcp_tool_set: chat_mcp_tool_set_class }
      )

      expect(described_class.providers_for(:admin_page)).to eq([ admin_page_class ])
      expect(described_class.providers_for(:chat_mcp_tool_set)).to eq([ chat_mcp_tool_set_class ])
    end

    it "returns sidebar page providers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "sidebar_ui_plugin", version: "1.0.0",
        provides: { sidebar_page: sidebar_page_class }
      )

      expect(described_class.providers_for(:sidebar_page)).to eq([ sidebar_page_class ])
    end

    it "returns workspace tab providers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "workspace_tab_plugin", version: "1.0.0",
        provides: { workspace_tab: workspace_tab_class }
      )

      expect(described_class.providers_for(:workspace_tab)).to eq([ workspace_tab_class ])
    end

    it "returns speech-to-text providers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "speech_to_text_plugin", version: "1.0.0",
        provides: { speech_to_text_provider: speech_to_text_provider_class }
      )

      expect(described_class.providers_for(:speech_to_text_provider)).to eq([ speech_to_text_provider_class ])
    end

    it "returns execution backend providers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "execution_backend_plugin", version: "1.0.0",
        provides: { execution_backend: execution_backend_class }
      )

      expect(described_class.providers_for(:execution_backend)).to eq([ execution_backend_class ])
    end

    it "returns an empty array when no plugin provides the requested extension point" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin", version: "1.0.0", provides: { mcp_tool_set: mcp_tool_set_class })

      expect(described_class.providers_for(:agent_provider)).to eq([])
    end

    it "returns an empty array when no plugins are registered" do
      expect(described_class.providers_for(:agent_provider)).to eq([])
    end

    it "excludes providers from plugins where PluginRecord.enabled is false" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "disabled_plugin", version: "1.0.0", provides: { agent_provider: agent_provider_class })
      PluginRecord.find_by!(name: "disabled_plugin").update!(enabled: false)

      expect(described_class.providers_for(:agent_provider)).to eq([])
    end

    it "includes non-disableable providers even if a stale row says disabled" do
      described_class.register(default_enabled: true, experimental: false, requires_syrus: nil,
        name: "required_plugin",
        version: "1.0.0",
        disableable: false,
        provides: { agent_provider: agent_provider_class }
      )
      PluginRecord.where(name: "required_plugin").update_all(enabled: false)

      expect(described_class.providers_for(:agent_provider)).to eq([ agent_provider_class ])
    end

    it "includes providers from enabled plugins and excludes disabled ones" do
      enabled_provider  = Class.new { include Syrus::Plugin::AgentProvider }
      disabled_provider = Class.new { include Syrus::Plugin::AgentProvider }

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "enabled_plugin",  version: "1.0.0", provides: { agent_provider: enabled_provider })
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "disabled_plugin", version: "1.0.0", provides: { agent_provider: disabled_provider })
      PluginRecord.find_by!(name: "disabled_plugin").update!(enabled: false)

      expect(described_class.providers_for(:agent_provider)).to eq([ enabled_provider ])
    end

    it "reuses plugin record snapshots briefly across provider lookups" do
      stub_const("Syrus::PluginRegistry::PLUGIN_RECORD_CACHE_TTL", 60.seconds)
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "cached_plugin", version: "1.0.0", provides: { agent_provider: agent_provider_class })
      described_class.clear_plugin_record_cache!

      queries = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
        sql = payload[:sql].to_s
        queries << sql if sql.match?(/\bFROM [`"]?plugin_records[`"]?/i)
      end

      expect(described_class.providers_for(:agent_provider)).to eq([ agent_provider_class ])
      expect(queries).not_to be_empty
      queries.clear
      expect(described_class.providers_for(:agent_provider)).to eq([ agent_provider_class ])
      expect(queries).to be_empty
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    # The test environment keeps the production TTL. Under a test-only TTL of
    # zero every lookup re-read the whole table, dozens of times per example.
    it "answers repeated lookups from one read of plugin records with the default TTL" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "default_ttl_plugin", version: "1.0.0", provides: { agent_provider: agent_provider_class })
      described_class.clear_plugin_record_cache!

      reads = 0
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
        reads += 1 if payload[:sql].to_s.match?(/\bFROM [`"]?plugin_records[`"]?/i)
      end

      3.times { expect(described_class.providers_for(:agent_provider)).to eq([ agent_provider_class ]) }
      expect(reads).to eq(1)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    # Registration and a lookup that finds a record missing both write the
    # manifest mirror. When they disagreed, every boot's registration rewrote
    # a record the lookup had written since, and bumped every user's
    # dashboard chrome revision.
    it "mirrors the same manifest onto a record from registration and from a lookup that creates it" do
      register = lambda do
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "mirror_plugin", version: "1.0.0", display_name: "Mirror", category: :tooling, nested: { key: :value },
          provides: { agent_provider: agent_provider_class })
      end
      register.call
      from_registration = PluginRecord.find_by!(name: "mirror_plugin").config.fetch("manifest")
      PluginRecord.where(name: "mirror_plugin").delete_all
      described_class.clear_plugin_record_cache!

      described_class.all_plugins
      record = PluginRecord.find_by!(name: "mirror_plugin")

      expect(record.config.fetch("manifest")).to eq(from_registration)
      expect { travel(1.minute) { register.call } }.not_to change { record.reload.updated_at }
    end

    describe "inside a transaction that wrote a plugin record" do
      before do
        described_class.register(default_enabled: false, disableable: true, experimental: false, requires_syrus: nil,
          name: "uncommitted_plugin", version: "1.0.0", provides: { agent_provider: agent_provider_class })
        described_class.clear_plugin_record_cache!
      end

      def enabled? = described_class.all_plugins.find { |manifest| manifest.name == "uncommitted_plugin" }.enabled?

      # Enabling a plugin and validating against it in one transaction (as
      # onboarding's provider connect does) read the snapshot from before the
      # enable: it is cleared only on commit.
      it "reads the writing thread's own uncommitted enable" do
        expect(enabled?).to be(false)

        ActiveRecord::Base.transaction do
          PluginRecord.find_by!(name: "uncommitted_plugin").update!(enabled: true)
          expect(enabled?).to be(true)
        end
        expect(enabled?).to be(true)
      end

      it "shares no uncommitted enable once the transaction rolls back" do
        expect(enabled?).to be(false)

        ActiveRecord::Base.transaction do
          PluginRecord.find_by!(name: "uncommitted_plugin").update!(enabled: true)
          expect(enabled?).to be(true)
          raise ActiveRecord::Rollback
        end

        expect(enabled?).to be(false)
        expect(described_class.uncommitted_plugin_record_write?).to be(false)
      end
    end

    it "clears the cached plugin record snapshot when plugin state changes" do
      stub_const("Syrus::PluginRegistry::PLUGIN_RECORD_CACHE_TTL", 60.seconds)
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "toggle_plugin", version: "1.0.0", provides: { agent_provider: agent_provider_class })

      expect(described_class.providers_for(:agent_provider)).to eq([ agent_provider_class ])
      PluginRecord.find_by!(name: "toggle_plugin").update!(enabled: false)

      expect(described_class.providers_for(:agent_provider)).to eq([])
    end

    # Never treat an installed plugin as enabled because enablement could not
    # be read: that can switch on a plugin the operator disabled, an execution
    # backend or an approval provider among them. A missing table has a
    # definite answer, the declared defaults; any other read error is retried
    # and then raised (formal/SyrusModel/EnablementRead.lean).
    describe "when plugin enablement cannot be read" do
      let(:off_by_default) { Class.new { include Syrus::Plugin::AgentProvider } }

      before do
        allow(described_class).to receive(:enablement_retry_sleep)
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0", provides: { agent_provider: agent_provider_class })
        described_class.register(disableable: true, experimental: false, requires_syrus: nil, name: "plugin_off", version: "1.0.0", default_enabled: false, provides: { agent_provider: off_by_default })
        # Each example's read is the first after the cache expired: a failure
        # to read is only seen when the registry goes back to the table.
        described_class.clear_plugin_record_cache!
      end

      it "uses the declared defaults when the plugin_records table does not exist yet" do
        allow(PluginRecord).to receive(:all).and_raise(ActiveRecord::StatementInvalid)
        allow(PluginRecord).to receive(:table_exists?).and_return(false)

        expect(described_class.providers_for(:agent_provider)).to eq([ agent_provider_class ])
      end

      it "uses the declared defaults when the database does not exist yet (db:create)" do
        allow(PluginRecord).to receive(:all).and_raise(ActiveRecord::NoDatabaseError)

        expect(described_class.providers_for(:agent_provider)).to eq([ agent_provider_class ])
      end

      it "raises instead of handing out every plugin when the database stays unavailable" do
        allow(PluginRecord).to receive(:all).and_raise(ActiveRecord::ConnectionNotEstablished)

        expect { described_class.providers_for(:agent_provider) }.to raise_error(described_class::EnablementUnavailable)
        expect { described_class.all_plugins }.to raise_error(described_class::EnablementUnavailable)
        expect { described_class.health }.to raise_error(described_class::EnablementUnavailable)
      end

      it "rechecks a stale negative table lookup before treating the table as missing" do
        allow(PluginRecord).to receive(:all).and_raise(ActiveRecord::ConnectionNotEstablished)
        allow(PluginRecord).to receive(:table_exists?).and_return(false, true)

        expect { described_class.providers_for(:agent_provider) }.to raise_error(described_class::EnablementUnavailable)
      end

      it "retries a transient error and answers from the records" do
        PluginRecord.find_by!(name: "plugin_a").update!(enabled: false)
        described_class.clear_plugin_record_cache!
        attempts = 0
        allow(PluginRecord).to receive(:all).and_wrap_original do |original|
          attempts += 1
          raise ActiveRecord::ConnectionNotEstablished if attempts < described_class::ENABLEMENT_READ_ATTEMPTS

          original.call
        end

        expect(described_class.providers_for(:agent_provider)).to eq([])
      end

      it "keeps every plugin only for an asset build, which has no instance to change" do
        allow(PluginRecord).to receive(:all).and_raise(ActiveRecord::ConnectionNotEstablished)
        stub_const("ENV", ENV.to_h.merge("SECRET_KEY_BASE_DUMMY" => "1"))

        expect(described_class.providers_for(:agent_provider)).to contain_exactly(agent_provider_class, off_by_default)
      end
    end
  end

  describe ".credential_types" do
    it "registers a typed consumer owned by the declaring credential type" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "mail_plugin",
        version: "1.0.0",
        credential_types: [
          {
            name: "mail_plugin.oauth",
            typed_consumer: { name: "mail_plugin.account_client", description: "Brokered mail access." }
          }
        ]
      )

      expect(described_class.credential_types.first.fetch("typed_consumer")).to eq(
        "name" => "mail_plugin.account_client",
        "description" => "Brokered mail access."
      )
    end

    it "rejects invalid and duplicate typed credential consumers at registration" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "invalid_consumer",
          version: "1.0.0",
          credential_types: [ { name: "invalid_consumer.oauth", typed_consumer: { name: "Invalid consumer", description: "Bad." } } ]
        )
      }.to raise_error(Syrus::PluginRegistry::RegistrationError)

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "first_consumer",
        version: "1.0.0",
        credential_types: [ { name: "first_consumer.oauth", typed_consumer: { name: "accounts.access", description: "First." } } ]
      )
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "second_consumer",
          version: "1.0.0",
          credential_types: [ { name: "second_consumer.oauth", typed_consumer: { name: "accounts.access", description: "Second." } } ]
        )
      }.to raise_error(Syrus::PluginRegistry::RegistrationError)
    end

    it "rejects typed credential consumers that collide with raw wrappers" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "wrapper_collision",
          version: "1.0.0",
          credential_types: [
            {
              name: "wrapper_collision.oauth",
              typed_consumer: { name: "credential.exec", description: "Unsafe collision." }
            }
          ]
        )
      }.to raise_error(Syrus::PluginRegistry::RegistrationError)
    end

    it "returns credential type declarations from enabled healthy plugins" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "credential_plugin",
        version: "1.0.0",
        credential_types: [
          {
            name: "credential_plugin.kubeconfig",
            label: "Kubernetes kubeconfig",
            description: "Cluster access material."
          }
        ]
      )

      expect(described_class.credential_types).to eq([
        {
          "name" => "credential_plugin.kubeconfig",
          "label" => "Kubernetes kubeconfig",
          "description" => "Cluster access material.",
          "plugin" => "credential_plugin"
        }
      ])
      expect(described_class.credential_type_names).to eq([ "credential_plugin.kubeconfig" ])
    end

    it "excludes credential types from disabled plugins" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "disabled_credential_plugin",
        version: "1.0.0",
        credential_type_names: [ "disabled_credential_plugin.kubeconfig" ]
      )
      PluginRecord.find_by!(name: "disabled_credential_plugin").update!(enabled: false)

      expect(described_class.credential_types).to eq([])
      expect(described_class.credential_type_names).to eq([])
    end

    it "lists every registered credential type only for an asset build when plugin_records is unavailable" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "fallback_credential_plugin",
        version: "1.0.0",
        credential_type_names: [ "fallback_credential_plugin.kubeconfig" ]
      )
      allow(described_class).to receive(:enablement_retry_sleep)
      # The read that fails is the first after the cache expired.
      described_class.clear_plugin_record_cache!
      allow(PluginRecord).to receive(:all).and_raise(ActiveRecord::ConnectionNotEstablished)

      expect { described_class.credential_type_names }.to raise_error(described_class::EnablementUnavailable)

      stub_const("ENV", ENV.to_h.merge("SECRET_KEY_BASE_DUMMY" => "1"))
      expect(described_class.credential_type_names).to eq([ "fallback_credential_plugin.kubeconfig" ])
    end
  end

  describe ".register" do
    it "stores the plugin manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "test_plugin", version: "1.0.0")
      manifests = described_class.all_plugins
      expect(manifests.size).to eq(1)
      expect(manifests.first.name).to eq("test_plugin")
      expect(manifests.first.version).to eq("1.0.0")
    end

    it "stores extra metadata on the manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "test_plugin", version: "1.0.0", author: "Alice")
      expect(described_class.all_plugins.first.metadata[:author]).to eq("Alice")
    end

    it "raises RegistrationError when the author is \"Syrus\"" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "test_plugin", version: "1.0.0", author: "Syrus")
      }.to raise_error(described_class::RegistrationError)
    end

    it "raises RegistrationError when the author is \"Syrus\" regardless of case or whitespace" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "test_plugin", version: "1.0.0", author: "  syrus  ")
      }.to raise_error(described_class::RegistrationError)
    end

    it "allows registering without an author" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "test_plugin", version: "1.0.0")
      }.not_to raise_error
    end

    it "raises RegistrationError for an unrecognized category" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "test_plugin", version: "1.0.0", category: "not_a_real_category")
      }.to raise_error(described_class::RegistrationError)
    end

    it "allows registering without a category" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "test_plugin", version: "1.0.0")
      }.not_to raise_error
    end

    it "accepts every canonical Syrus::Plugin::Category key" do
      Syrus::Plugin::Category.values.each do |category|
        expect {
          described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "test_plugin_#{category}", version: "1.0.0", category: category)
        }.not_to raise_error
      end
    end

    it "stores description, homepage, and icon_url on the manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name:        "rich_plugin",
        version:     "2.0.0",
        description: "A richly annotated plugin.",
        homepage:    "https://example.com/rich_plugin",
        icon_url:    "https://example.com/icon.png"
      )
      manifest = described_class.all_plugins.first
      expect(manifest.description).to eq("A richly annotated plugin.")
      expect(manifest.homepage).to eq("https://example.com/rich_plugin")
      expect(manifest.icon_url).to eq("https://example.com/icon.png")
    end

    it "stores experimental status on the manifest and PluginRecord" do
      expect {
        described_class.register(disableable: true, requires_syrus: nil, name: "experimental_plugin", version: "1.0.0", experimental: true, default_enabled: false)
      }.not_to change(AppSetting, :count)

      manifest = described_class.all_plugins.first
      record = PluginRecord.find_by!(name: "experimental_plugin")
      expect(manifest).to be_experimental
      expect(record.experimental).to be(true)
      expect(record.default_enabled).to be(false)
      expect(record.enabled).to be(false)
      expect(manifest.enabled?).to be(false)
    end

    it "rejects experimental plugins declared default-enabled" do
      expect {
        described_class.register(default_enabled: true, disableable: true, requires_syrus: nil, name: "unsafe_default", version: "1.0.0", experimental: true)
      }.to raise_error(described_class::RegistrationError)
    end

    it "preserves a disabled plugin when it is promoted from experimental" do
      described_class.register(disableable: true, requires_syrus: nil, name: "promoted_plugin", version: "1.0.0", experimental: true, default_enabled: false)
      record = PluginRecord.find_by!(name: "promoted_plugin")
      expect(record.enabled).to be(false)
      expect(record.ever_enabled).to be(false)

      described_class.register(default_enabled: true, disableable: true, requires_syrus: nil, name: "promoted_plugin", version: "1.0.1", experimental: false)

      manifest = described_class.all_plugins.first
      expect(record.reload.experimental).to be(false)
      expect(record.enabled).to be(false)
      expect(manifest.enabled?).to be(false)
    end

    it "treats experimental plugins as enabled after the instance opts in" do
      AppSetting.current.update!(beta_mode_enabled: true)

      described_class.register(disableable: true, requires_syrus: nil, name: "opted_in_experimental_plugin", version: "1.0.0", experimental: true, default_enabled: false)

      manifest = described_class.all_plugins.first
      record = PluginRecord.find_by!(name: "opted_in_experimental_plugin")
      expect(record.enabled).to be(false)
      expect(manifest.enabled?).to be(false)
    end

    it "stores plugin-provided links on the manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "linked_plugin",
        version: "1.0.0",
        links: [
          { label: "Open Linked Plugin", href: "/linked", description: "Primary surface", kind: "surface", enabled_only: true }
        ]
      )

      expect(described_class.all_plugins.first.links).to eq([
        {
          "label" => "Open Linked Plugin",
          "href" => "/linked",
          "description" => "Primary surface",
          "kind" => "surface",
          "enabled_only" => true
        }
      ])
    end

    it "stores credential type names on the manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "k8s_cluster",
        version: "1.0.0",
        credential_type_names: [ "k8s_cluster.kubeconfig" ]
      )

      expect(described_class.all_plugins.first.credential_types).to eq([
        { "name" => "k8s_cluster.kubeconfig" }
      ])
    end

    it "accepts credential type display metadata" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "k8s_cluster",
        version: "1.0.0",
        credential_types: {
          name: "k8s_cluster.kubeconfig",
          label: "Kubernetes kubeconfig",
          description: "Cluster access material."
        }
      )

      expect(described_class.all_plugins.first.credential_types).to eq([
        {
          "name" => "k8s_cluster.kubeconfig",
          "label" => "Kubernetes kubeconfig",
          "description" => "Cluster access material."
        }
      ])
    end

    it "accepts credential type declarations from the manifest DSL" do
      definition = Syrus::PluginApi::Definition.new(
        name: "k8s_cluster",
        namespace: Module.new,
        lib_dir: Rails.root.to_s
      )
      definition.default_enabled true
      definition.disableable true
      definition.experimental false
      definition.requires_syrus nil
      definition.credential_type_names "k8s_cluster.token"
      definition.credential_types(
        name: "k8s_cluster.kubeconfig",
        label: "Kubernetes kubeconfig",
        description: "Cluster access material."
      )

      expect(definition.manifest_arguments.fetch(:credential_types)).to eq([
        { name: "k8s_cluster.token" },
        {
          name: "k8s_cluster.kubeconfig",
          label: "Kubernetes kubeconfig",
          description: "Cluster access material."
        }
      ])
    end

    it "accepts experimental from the manifest DSL" do
      plugin = Module.new do
        extend Syrus::PluginApi

        syrus_plugin "dsl_experimental_plugin" do
          default_enabled true
          disableable true
          experimental true
          requires_syrus nil
        end
      end

      expect(plugin.syrus_plugin_definition.manifest_arguments.fetch(:experimental)).to be(true)
    end

    it "accepts localized metadata keys from the manifest DSL" do
      definition = Syrus::PluginApi::Definition.new(
        name: "localized_plugin",
        namespace: Module.new,
        lib_dir: Rails.root.to_s
      )
      definition.default_enabled true
      definition.disableable true
      definition.experimental false
      definition.requires_syrus nil
      definition.display_name_i18n_key "localized_plugin:plugin.display_name"
      definition.description_i18n_key "localized_plugin:plugin.description"
      definition.long_description_i18n_key "localized_plugin:plugin.long_description"

      expect(definition.manifest_arguments).to include(
        display_name_i18n_key: "localized_plugin:plugin.display_name",
        description_i18n_key: "localized_plugin:plugin.description",
        long_description_i18n_key: "localized_plugin:plugin.long_description"
      )
    end

    it "rejects invalid credential type names" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "k8s_cluster",
          version: "1.0.0",
          credential_type_names: [ "K8S Cluster" ]
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "rejects credential type names that are not namespaced to the declaring plugin" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "k8s_cluster",
          version: "1.0.0",
          credential_type_names: [ "other_plugin.kubeconfig" ]
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "rejects duplicate credential type names within one plugin" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "k8s_cluster",
          version: "1.0.0",
          credential_type_names: [ "k8s_cluster.kubeconfig", "k8s_cluster.kubeconfig" ]
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "exposes the credential type name pattern for credential stores" do
      expect("k8s_cluster.kubeconfig").to match(described_class.credential_type_name_pattern)
      expect("ssh_private_key").to match(described_class.credential_type_name_pattern)
      expect("github/pat").not_to match(described_class.credential_type_name_pattern)
    end

    it "allows credential_store to declare reserved default credential type names" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "credential_store",
        version: "1.0.0",
        credential_type_names: [ "ssh_private_key", "token", "credential_store.generic" ]
      )
      PluginRecord.find_by!(name: "credential_store").update!(enabled: true)

      expect(described_class.credential_type_names).to include("ssh_private_key", "token", "credential_store.generic")
    end

    it "rejects unnamespaced credential type names from other plugins" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "other_plugin",
          version: "1.0.0",
          credential_type_names: [ "ssh_private_key" ]
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "replaces a plugin's prior credential type declaration when it re-registers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "replace_credential_plugin",
        version: "1.0.0",
        credential_type_names: [ "replace_credential_plugin.token" ]
      )
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "replace_credential_plugin",
        version: "1.0.1",
        credential_type_names: [ "replace_credential_plugin.kubeconfig" ]
      )

      expect(described_class.credential_type_names).to eq([ "replace_credential_plugin.kubeconfig" ])
    end

    it "rejects plugin-provided links without a label or href" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "bad_link_plugin", version: "1.0.0", links: [ { label: "Broken" } ])
      }.to raise_error(described_class::RegistrationError)
    end

    it "accepts plugin-provided links from the manifest DSL" do
      definition = Syrus::PluginApi::Definition.new(
        name: "linked_plugin",
        namespace: Module.new,
        lib_dir: Rails.root.to_s
      )
      definition.default_enabled true
      definition.disableable true
      definition.experimental false
      definition.requires_syrus nil
      definition.link "Open Linked Plugin", "/linked", description: "Primary surface"

      expect(definition.manifest_arguments.fetch(:links)).to eq([
        {
          label: "Open Linked Plugin",
          href: "/linked",
          description: "Primary surface",
          kind: "surface",
          enabled_only: true
        }
      ])
    end

    it "accepts an empty provides hash" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "empty_plugin", version: "0.1.0", provides: {})
      }.not_to raise_error
    end

    it "stores declared plugin event types on the manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "event_plugin", version: "1.0.0",
        events: { "event_plugin.changed" => :async }
      )

      expect(described_class.registered_events).to eq("event_plugin.changed" => :async)
    end

    it "rejects plugin event names that collide with core events" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          events: { "job.closed" => :inline }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "rejects duplicate event names across plugins" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "first_plugin", version: "1.0.0",
        events: { "shared.changed" => :async }
      )

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "second_plugin", version: "1.0.0",
          events: { "shared.changed" => :async }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "accepts valid extension points with correct interface modules" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "full_plugin", version: "1.0.0",
          provides: {
            agent_provider:     agent_provider_class,
            chat_provider:      chat_provider_class,
            mcp_tool_set:       mcp_tool_set_class,
            input_source:       input_source_class,
            "test_insights:parser" => test_result_parser_class,
            preview_provider:   preview_provider_class,
            admin_page:         admin_page_class,
            sidebar_page:       sidebar_page_class,
            chat_mcp_tool_set:  chat_mcp_tool_set_class,
            source_control_provider: source_control_provider_class,
            artifact_renderer:  artifact_renderer_class,
            platform_delivery: platform_delivery_class,
            workspace_tab:      workspace_tab_class,
            slug_type:          slug_type_class
          }
        )
      }.not_to raise_error
    end

    it "accepts an array of artifact_renderer classes (multiple renderers per plugin)" do
      second_renderer = Class.new { include Syrus::Plugin::ArtifactRenderer }

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "multi_renderer_plugin", version: "1.0.0",
          provides: { artifact_renderer: [ artifact_renderer_class, second_renderer ] }
        )
      }.not_to raise_error

      expect(described_class.providers_for(:artifact_renderer))
        .to contain_exactly(artifact_renderer_class, second_renderer)
    end

    it "raises RegistrationError when artifact_renderer class lacks the interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { artifact_renderer: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "raises RegistrationError for unknown extension point keys" do
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { unknown_point: agent_provider_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "rejects every removed Ecosystem extension point as unknown" do
      removed = %i[
        prepare_detector grade_detector grader_type grader_augmentor review_criteria_provider
        autofix_command dependency_audit_command focused_test_command coverage_analyzer
        affected_test_analyzer ci_log_parser prompt_injector diff_review_file_pattern_provider
        build_system_graph_provider
      ]

      removed.each do |extension_point|
        expect {
          described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
            name: "legacy_#{extension_point}", version: "1.0.0",
            provides: { extension_point => agent_provider_class }
          )
        }.to raise_error(described_class::RegistrationError)
      end
    end

    it "raises RegistrationError when class does not include the required interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { agent_provider: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "raises RegistrationError when mcp_tool_set class lacks the interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { mcp_tool_set: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "raises RegistrationError when chat_provider class lacks the interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { chat_provider: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "raises RegistrationError when input_source class lacks the interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { input_source: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    # A plugin-hosted point has no core-declared interface: its shape is the
    # host's business. Core still enforces interfaces on its own points.
    it "does not impose a core interface on a plugin-hosted extension point" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { "test_insights:parser" => plain_class }
        )
      }.not_to raise_error
    end

    it "raises RegistrationError when preview_provider class lacks the interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { preview_provider: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "raises RegistrationError when slug_type class lacks the interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { slug_type: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "raises RegistrationError when platform_delivery class lacks the interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { platform_delivery: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "raises RegistrationError when workspace_tab class lacks the interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { workspace_tab: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "raises RegistrationError when speech_to_text_provider class lacks the interface module" do
      plain_class = Class.new

      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
          name: "bad_plugin", version: "1.0.0",
          provides: { speech_to_text_provider: plain_class }
        )
      }.to raise_error(described_class::RegistrationError)
    end

    it "allows the same extension point to be provided by multiple plugins" do
      second_provider = Class.new { include Syrus::Plugin::AgentProvider }

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0", provides: { agent_provider: agent_provider_class })
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_b", version: "1.0.0", provides: { agent_provider: second_provider })

      expect(described_class.providers_for(:agent_provider)).to contain_exactly(agent_provider_class, second_provider)
    end

    it "resolves a registered platform_delivery provider by its platform_key" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "discord_plugin", version: "1.0.0",
        provides: { platform_delivery: platform_delivery_class }
      )

      providers = described_class.providers_for(:platform_delivery)
      expect(providers).to contain_exactly(platform_delivery_class)
      expect(providers.first.platform_key).to eq("discord")
    end

    it "excludes a disabled plugin's platform_delivery provider from providers_for" do
      described_class.register(disableable: true, experimental: false, requires_syrus: nil,
        name: "discord_plugin", version: "1.0.0", default_enabled: false,
        provides: { platform_delivery: platform_delivery_class }
      )

      expect(described_class.providers_for(:platform_delivery)).to be_empty
    end

    context "MCP tool name collision detection" do
      def make_tool_set(*tool_names)
        names = tool_names
        Class.new do
          include Syrus::Plugin::McpToolSet
          define_method(:tool_definitions) { names.map { |n| { name: n } } }
          define_singleton_method(:tool_definitions) { names.map { |n| { name: n } } }
          def self.available_for?(_repo) = true
          def handle(tool_name, params, context) = nil
        end
      end

      it "publicly inventories tiered and context-aware tool sets with nil selectors" do
        tiered = Class.new do
          def self.tool_definitions(tier:)
            raise "expected inventory tier" unless tier.nil?

            [ { name: "tiered_tool" } ]
          end
        end
        contextual = Class.new do
          def self.tool_definitions(context:)
            raise "expected inventory context" unless context.nil?

            [ { name: "contextual_tool" } ]
          end
        end

        expect(described_class.all_tool_definitions(tiered)).to contain_exactly(name: "tiered_tool")
        expect(described_class.all_tool_definitions(contextual)).to contain_exactly(name: "contextual_tool")
      end

      it "raises RegistrationError when a second tool set registers a name already claimed by a first" do
        set_a = make_tool_set("tool_one", "tool_two")
        set_b = make_tool_set("tool_three", "tool_one")

        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0", provides: { mcp_tool_set: set_a })

        expect {
          described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_b", version: "1.0.0", provides: { mcp_tool_set: set_b })
        }.to raise_error(described_class::RegistrationError)
      end

      it "raises RegistrationError when a plugin claims a built-in workflow tool name" do
        set = make_tool_set("read_live_state")

        expect {
          described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "shadow_core", version: "1.0.0", provides: { mcp_tool_set: set })
        }.to raise_error(described_class::RegistrationError)
      end

      it "does not raise when two tool sets share no tool names" do
        set_a = make_tool_set("tool_alpha")
        set_b = make_tool_set("tool_beta")

        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0", provides: { mcp_tool_set: set_a })

        expect {
          described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_b", version: "1.0.0", provides: { mcp_tool_set: set_b })
        }.not_to raise_error
      end

      it "does not add the second plugin when its registration raises a collision" do
        set_a = make_tool_set("colliding_tool")
        set_b = make_tool_set("colliding_tool")

        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0", provides: { mcp_tool_set: set_a })

        begin
          described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_b", version: "1.0.0", provides: { mcp_tool_set: set_b })
        rescue described_class::RegistrationError
          nil
        end

        expect(described_class.all_plugins.map(&:name)).to eq([ "plugin_a" ])
      end
    end

    context "workspace tab id collision detection" do
      def make_tab_set(*ids)
        tab_ids = ids
        Class.new do
          include Syrus::Plugin::WorkspaceTab
          define_singleton_method(:workspace_tabs) { tab_ids.map { |id| { id: id, label: id, component: "x/Y" } } }
        end
      end

      it "raises RegistrationError when a second plugin registers a tab id already claimed by a first" do
        set_a = make_tab_set("plugin_a.status")
        set_b = make_tab_set("plugin_a.status")

        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0", provides: { workspace_tab: set_a })

        expect {
          described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_b", version: "1.0.0", provides: { workspace_tab: set_b })
        }.to raise_error(described_class::RegistrationError)
      end

      it "does not raise when two workspace tab providers use different ids" do
        set_a = make_tab_set("plugin_a.status")
        set_b = make_tab_set("plugin_b.status")

        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0", provides: { workspace_tab: set_a })

        expect {
          described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_b", version: "1.0.0", provides: { workspace_tab: set_b })
        }.not_to raise_error
      end

      it "does not add the second plugin when its registration raises a tab id collision" do
        set_a = make_tab_set("colliding_tab")
        set_b = make_tab_set("colliding_tab")

        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0", provides: { workspace_tab: set_a })

        begin
          described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_b", version: "1.0.0", provides: { workspace_tab: set_b })
        rescue described_class::RegistrationError
          nil
        end

        expect(described_class.all_plugins.map(&:name)).to eq([ "plugin_a" ])
      end
    end

    it "creates a PluginRecord using the plugin default when none exists" do
      expect {
        described_class.register(disableable: true, experimental: false, requires_syrus: nil, name: "new_plugin", version: "1.0.0", default_enabled: false)
      }.to change { PluginRecord.where(name: "new_plugin", enabled: false, default_enabled: false).count }.by(1)
    end

    it "reconstructs all raw and localized metadata when a PluginRecord is missing" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "localized_plugin",
        version: "1.0.0",
        display_name: "Raw name",
        display_name_i18n_key: "localized_plugin:plugin.display_name",
        description: "Raw description",
        description_i18n_key: "localized_plugin:plugin.description",
        long_description: "Raw long description",
        long_description_i18n_key: "localized_plugin:plugin.long_description"
      )
      PluginRecord.find_by!(name: "localized_plugin").destroy!

      described_class.all_plugins

      expect(PluginRecord.find_by!(name: "localized_plugin").config.fetch("manifest")).to include(
        "display_name_i18n_key" => "localized_plugin:plugin.display_name",
        "description_i18n_key" => "localized_plugin:plugin.description",
        "long_description" => "Raw long description",
        "long_description_i18n_key" => "localized_plugin:plugin.long_description"
      )
    end

    it "does not flip enabled on an existing PluginRecord" do
      PluginRecord.create!(name: "existing_plugin", enabled: false, default_enabled: false)
      described_class.register(disableable: true, experimental: false, requires_syrus: nil, name: "existing_plugin", version: "1.0.0", default_enabled: true)
      expect(PluginRecord.find_by!(name: "existing_plugin").enabled).to be(false)
    end

    it "preserves enabled on an existing PluginRecord when the default changes to false" do
      PluginRecord.create!(name: "existing_plugin", enabled: true, default_enabled: true)
      described_class.register(disableable: true, experimental: false, requires_syrus: nil, name: "existing_plugin", version: "1.0.0", default_enabled: false)

      expect(PluginRecord.find_by!(name: "existing_plugin")).to have_attributes(
        enabled: true,
        default_enabled: false
      )
    end

    it "forces non-disableable plugin records enabled" do
      described_class.register(experimental: false, requires_syrus: nil, name: "required_plugin", version: "1.0.0", default_enabled: false, disableable: false)

      record = PluginRecord.find_by!(name: "required_plugin")
      expect(record).to have_attributes(enabled: true, default_enabled: false, disableable: false)
    end

    it "is resilient when the plugin_records table does not exist" do
      allow(PluginRecord).to receive(:find_or_initialize_by).and_raise(ActiveRecord::StatementInvalid)
      allow(PluginRecord).to receive(:table_exists?).and_return(false)
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "resilient_plugin", version: "1.0.0")
      }.not_to raise_error
      expect(described_class.all_plugins.map(&:name)).to include("resilient_plugin")
    end

    # Registration never needs the database; reading enablement does, and an
    # unreadable answer raises rather than guessing (see "when plugin
    # enablement cannot be read").
    it "is resilient when the database is unavailable during boot" do
      allow(PluginRecord).to receive(:find_or_initialize_by).and_raise(ActiveRecord::ConnectionNotEstablished)
      expect {
        described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "boot_plugin", version: "1.0.0")
      }.not_to raise_error
      expect(described_class.registered_names).to include("boot_plugin")
    end

    context "direct registration (register(:extension_point, provider))" do
      it "registers a provider for a known extension point" do
        provider = Class.new { include Syrus::Plugin::Callbacks }
        described_class.register_direct(:callbacks, provider)
        expect(described_class.providers_for(:callbacks)).to eq([ provider ])
      end

      it "accumulates multiple providers in registration order" do
        first  = Class.new { include Syrus::Plugin::Callbacks }
        second = Class.new { include Syrus::Plugin::Callbacks }
        described_class.register_direct(:callbacks, first)
        described_class.register_direct(:callbacks, second)
        expect(described_class.providers_for(:callbacks)).to eq([ first, second ])
      end

      it "raises ArgumentError for unknown extension points" do
        expect { described_class.register_direct(:unknown_point, Class.new) }
          .to raise_error(ArgumentError)
      end
    end
  end

  describe ".reset!" do
    it "clears all registered plugins" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin", version: "1.0.0")
      expect(described_class.all_plugins).not_to be_empty

      described_class.reset!

      expect(described_class.all_plugins).to be_empty
    end

    it "clears providers so providers_for returns an empty array" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin", version: "1.0.0", provides: { agent_provider: agent_provider_class })
      described_class.reset!

      expect(described_class.providers_for(:agent_provider)).to eq([])
    end

    it "clears all registered providers" do
      described_class.register_direct(:callbacks, Class.new { include Syrus::Plugin::Callbacks })
      described_class.reset!
      expect(described_class.providers_for(:callbacks)).to eq([])
    end
  end

  describe "Manifest" do
    it "is a Data object with registration metadata and enabled state" do
      described_class.register(requires_syrus: nil,
        name:        "manifest_plugin",
        display_name: "Manifest Plugin",
        display_name_i18n_key: "manifest_plugin:plugin.display_name",
        version:     "3.0.0",
        custom_key:  "value",
        description: "Desc",
        description_i18n_key: "manifest_plugin:plugin.description",
        long_description_i18n_key: "manifest_plugin:plugin.long_description",
        homepage:    "https://example.com",
        default_enabled: false,
        disableable: true,
        experimental: true,
        category: "tooling"
      )
      manifest = described_class.all_plugins.first

      expect(manifest).to be_a(Syrus::Plugin::Manifest)
      expect(manifest.name).to eq("manifest_plugin")
      expect(manifest.display_name).to eq("Manifest Plugin")
      expect(manifest.display_name_i18n_key).to eq("manifest_plugin:plugin.display_name")
      expect(manifest.version).to eq("3.0.0")
      expect(manifest.provides).to eq({})
      expect(manifest.metadata).to eq({ custom_key: "value" })
      expect(manifest.description).to eq("Desc")
      expect(manifest.description_i18n_key).to eq("manifest_plugin:plugin.description")
      expect(manifest.long_description_i18n_key).to eq("manifest_plugin:plugin.long_description")
      expect(manifest.homepage).to eq("https://example.com")
      expect(manifest.icon_url).to be_nil
      expect(manifest.enabled).to be(false)
      expect(manifest.default_enabled).to be(false)
      expect(manifest.disableable).to be(true)
      expect(manifest.experimental).to be(true)
      expect(manifest.category).to eq("tooling")
    end

    it "exposes enabled? as a boolean predicate" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "pred_plugin", version: "1.0.0")
      manifest = described_class.all_plugins.first
      expect(manifest.enabled?).to be(true)
    end
  end

  describe "Manifest home_queue and tick_interval" do
    it "defaults home_queue to :default" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "tick_plugin", version: "1.0.0")
      expect(described_class.all_plugins.first.home_queue).to eq(:default)
    end

    it "stores a custom home_queue on the manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "tick_plugin", version: "1.0.0", home_queue: :control_plane)
      expect(described_class.all_plugins.first.home_queue).to eq(:control_plane)
    end

    it "defaults tick_interval to nil" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "tick_plugin", version: "1.0.0")
      expect(described_class.all_plugins.first.tick_interval).to be_nil
    end

    it "stores a tick_interval on the manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "tick_plugin", version: "1.0.0", tick_interval: 5.minutes)
      expect(described_class.all_plugins.first.tick_interval).to eq(5.minutes)
    end
  end

  describe "Manifest depends_on" do
    it "defaults to an empty array" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "no_deps_plugin", version: "1.0.0")
      expect(described_class.all_plugins.first.depends_on).to eq([])
    end

    it "stores declared dependency names on the manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "base_plugin", version: "1.0.0")
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "dependent_plugin", version: "1.0.0", depends_on: [ "base_plugin" ])

      manifest = described_class.all_plugins.find { |m| m.name == "dependent_plugin" }
      expect(manifest.depends_on).to eq([ "base_plugin" ])
    end

    it "stringifies symbol dependency names" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "base_plugin", version: "1.0.0")
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "dependent_plugin", version: "1.0.0", depends_on: [ :base_plugin ])

      manifest = described_class.all_plugins.find { |m| m.name == "dependent_plugin" }
      expect(manifest.depends_on).to eq([ "base_plugin" ])
    end

    it "supports multiple dependencies" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "ruby", version: "1.0.0")
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "javascript", version: "1.0.0")
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "rails", version: "1.0.0", depends_on: [ "ruby", "javascript" ])

      manifest = described_class.all_plugins.find { |m| m.name == "rails" }
      expect(manifest.depends_on).to eq([ "ruby", "javascript" ])
    end
  end

  describe "Manifest prepare_priority" do
    it "defaults to 100" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "no_priority_plugin", version: "1.0.0")
      expect(described_class.all_plugins.first.prepare_priority).to eq(100)
    end

    it "stores a declared priority on the manifest" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "high_priority_plugin", version: "1.0.0", prepare_priority: 10)
      expect(described_class.all_plugins.first.prepare_priority).to eq(10)
    end
  end

  describe ".providers_for prepare_priority ordering" do
    let(:low_provider) { Class.new { include Syrus::Plugin::Callbacks } }
    let(:high_provider) { Class.new { include Syrus::Plugin::Callbacks } }

    it "orders manifest-registered providers by ascending prepare_priority, not registration order" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "low_priority_plugin", version: "1.0.0", prepare_priority: 200,
                                provides: { callbacks: low_provider })
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "high_priority_plugin", version: "1.0.0", prepare_priority: 10,
                                provides: { callbacks: high_provider })

      expect(described_class.providers_for(:callbacks)).to eq([ high_provider, low_provider ])
    end

    it "keeps registration order among equal (default) priorities" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "first_plugin", version: "1.0.0", provides: { callbacks: low_provider })
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "second_plugin", version: "1.0.0", provides: { callbacks: high_provider })

      expect(described_class.providers_for(:callbacks)).to eq([ low_provider, high_provider ])
    end
  end

  describe ".validate_dependencies!" do
    it "does not raise when every depends_on name resolves to a registered plugin" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "base_plugin", version: "1.0.0")
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "dependent_plugin", version: "1.0.0", depends_on: [ "base_plugin" ])

      expect { described_class.validate_dependencies! }.not_to raise_error
    end

    it "does not raise when no plugin declares depends_on" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "solo_plugin", version: "1.0.0")

      expect { described_class.validate_dependencies! }.not_to raise_error
    end

    it "raises RegistrationError naming the dependent plugin and the unresolved dependency" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "dependent_plugin", version: "1.0.0", depends_on: [ "missing_plugin" ])

      expect { described_class.validate_dependencies! }
        .to raise_error(described_class::RegistrationError)
    end

    it "is resilient to registration order - a dependency registered after its dependent still resolves" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "dependent_plugin", version: "1.0.0", depends_on: [ "base_plugin" ])
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "base_plugin", version: "1.0.0")

      expect { described_class.validate_dependencies! }.not_to raise_error
    end
  end

  describe ".fire_boot_callbacks!" do
    let(:callbacks_class) do
      Class.new do
        include Syrus::Plugin::Callbacks
        def self.on_boot = @booted = true
        def self.booted? = @booted
      end
    end

    it "calls on_boot on enabled callback providers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "boot_plugin", version: "1.0.0", provides: { callbacks: callbacks_class })

      described_class.fire_boot_callbacks!

      expect(callbacks_class.booted?).to be(true)
    end

    it "does not call on_boot on disabled plugins" do
      disabled_callbacks = Class.new do
        include Syrus::Plugin::Callbacks
        def self.on_boot = @booted = true
        def self.booted? = @booted
      end

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "disabled_boot_plugin", version: "1.0.0", provides: { callbacks: disabled_callbacks })
      PluginRecord.find_by!(name: "disabled_boot_plugin").update!(enabled: false)

      described_class.fire_boot_callbacks!

      expect(disabled_callbacks.booted?).to be_falsey
    end

    it "logs and continues when a provider raises on_boot" do
      raising_callbacks = Class.new do
        include Syrus::Plugin::Callbacks
        def self.on_boot = raise "boot error"
      end

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "raising_plugin", version: "1.0.0", provides: { callbacks: raising_callbacks })
      allow(Rails.logger).to receive(:warn)

      expect { described_class.fire_boot_callbacks! }.not_to raise_error
      expect(Rails.logger).to have_received(:warn).with(/on_boot failed/)
    end

    it "drains effects registered during a failing on_boot" do
      raising_callbacks = Class.new do
        include Syrus::Plugin::Callbacks
        class << self
          attr_reader :cleaned_up

          def on_boot
            effect { @cleaned_up = true }
            raise "boot error"
          end
        end
      end

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "raising_effect_plugin", version: "1.0.0", provides: { callbacks: raising_callbacks })
      allow(Rails.logger).to receive(:warn)

      described_class.fire_boot_callbacks!

      expect(raising_callbacks.cleaned_up).to be(true)
    end

    it "does not drain effects after a successful on_boot" do
      cleaned_up = false
      succeeding_callbacks = Class.new do
        include Syrus::Plugin::Callbacks
      end
      succeeding_callbacks.define_singleton_method(:on_boot) { effect { cleaned_up = true } }

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "succeeding_effect_plugin", version: "1.0.0", provides: { callbacks: succeeding_callbacks })

      described_class.fire_boot_callbacks!

      expect(cleaned_up).to be(false)

      Syrus::Plugin::EffectRegistry.drain!("succeeding_effect_plugin")

      expect(cleaned_up).to be(true)
    end
  end

  describe ".fire_shutdown_callbacks!" do
    let(:callbacks_class) do
      Class.new do
        include Syrus::Plugin::Callbacks
        def self.on_shutdown = @shut_down = true
        def self.shut_down? = @shut_down
      end
    end

    it "calls on_shutdown on enabled callback providers" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "shutdown_plugin", version: "1.0.0", provides: { callbacks: callbacks_class })

      described_class.fire_shutdown_callbacks!

      expect(callbacks_class.shut_down?).to be(true)
    end

    it "logs and continues when a provider raises on_shutdown" do
      raising_callbacks = Class.new do
        include Syrus::Plugin::Callbacks
        def self.on_shutdown = raise "shutdown error"
      end

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "raising_shutdown_plugin", version: "1.0.0", provides: { callbacks: raising_callbacks })
      allow(Rails.logger).to receive(:warn)

      expect { described_class.fire_shutdown_callbacks! }.not_to raise_error
      expect(Rails.logger).to have_received(:warn).with(/on_shutdown failed/)
    end

    it "drains effects left over from an earlier on_enable/on_boot even when on_shutdown itself is a no-op" do
      noop_shutdown_callbacks = Class.new { include Syrus::Plugin::Callbacks }

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "noop_shutdown_plugin", version: "1.0.0", provides: { callbacks: noop_shutdown_callbacks })

      cleaned_up = false
      Syrus::Plugin::EffectRegistry.register("noop_shutdown_plugin") { cleaned_up = true }

      described_class.fire_shutdown_callbacks!

      expect(cleaned_up).to be(true)
    end

    it "still drains registered effects when on_shutdown itself raises" do
      raising_callbacks = Class.new do
        include Syrus::Plugin::Callbacks
        def self.on_shutdown = raise "shutdown error"
      end

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "raising_shutdown_effect_plugin", version: "1.0.0", provides: { callbacks: raising_callbacks })
      allow(Rails.logger).to receive(:warn)

      cleaned_up = false
      Syrus::Plugin::EffectRegistry.register("raising_shutdown_effect_plugin") { cleaned_up = true }

      described_class.fire_shutdown_callbacks!

      expect(cleaned_up).to be(true)
    end
  end

  describe ".registered_names" do
    it "returns registered plugin names without consulting PluginRecord state" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0")
      allow(PluginRecord).to receive(:all).and_raise(ActiveRecord::ConnectionNotEstablished)

      expect(described_class.registered_names).to eq([ "plugin_a" ])
    end
  end

  describe ".all_plugins" do
    it "returns a snapshot that is not affected by subsequent registrations" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_a", version: "1.0.0")
      snapshot = described_class.all_plugins
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "plugin_b", version: "2.0.0")

      expect(snapshot.size).to eq(1)
      expect(described_class.all_plugins.size).to eq(2)
    end

    it "reflects current enabled state from DB" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "toggled_plugin", version: "1.0.0")
      PluginRecord.find_by!(name: "toggled_plugin").update!(enabled: false)

      manifest = described_class.all_plugins.find { |m| m.name == "toggled_plugin" }
      expect(manifest.enabled).to be(false)
      expect(manifest.enabled?).to be(false)
    end

    it "reports the declared default for plugins without a PluginRecord (table missing guard)" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "unrecorded", version: "1.0.0")
      described_class.register(disableable: true, experimental: false, requires_syrus: nil, name: "unrecorded_off", version: "1.0.0", default_enabled: false)
      allow(PluginRecord).to receive(:all).and_raise(ActiveRecord::StatementInvalid)
      allow(PluginRecord).to receive(:table_exists?).and_return(false)

      manifests = described_class.all_plugins.index_by(&:name)
      expect(manifests.fetch("unrecorded").enabled?).to be(true)
      expect(manifests.fetch("unrecorded_off").enabled?).to be(false)
    end
  end

  # Provider, capability and plugin-list lookups run many times per request
  # and per Job transition. Which plugins are enabled is worked out once for
  # the registry generation, plugin-record snapshot and beta-mode answer it
  # came from, and again as soon as any of them moves.
  describe "enablement across repeated lookups" do
    let(:steady_provider) { Class.new { include Syrus::Plugin::Callbacks } }
    let(:beta_provider) { Class.new { include Syrus::Plugin::Callbacks } }

    before do
      stub_const("Syrus::PluginRegistry::PLUGIN_RECORD_CACHE_TTL", 60.seconds)
      AppSetting.current.update!(beta_mode_enabled: true)
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "steady_plugin", version: "1.0.0", provides: { callbacks: steady_provider })
      described_class.register(default_enabled: false, disableable: true, experimental: true, requires_syrus: nil,
        name: "beta_plugin", version: "1.0.0", provides: { callbacks: beta_provider })
      PluginRecord.find_by!(name: "beta_plugin").update!(enabled: true)
      # The lookups right after a write read the records afresh.
      2.times { look_up }
    end

    # What a caller sees: the providers handed out, and the plugins
    # all_plugins reports enabled.
    def look_up
      [ described_class.providers_for(:callbacks), described_class.all_plugins.select(&:enabled?).map(&:name) ]
    end

    it "answers repeated lookups without working out each plugin's enablement again" do
      allow(described_class).to receive(:plugin_enabled?).and_call_original

      3.times { expect(look_up).to eq([ [ steady_provider, beta_provider ], %w[steady_plugin beta_plugin] ]) }

      expect(described_class).not_to have_received(:plugin_enabled?)
    end

    # update_columns runs no commit callback: a write from another process
    # reaches this one only through the expiring snapshot.
    it "sees a disable another process wrote once the shared snapshot expires" do
      PluginRecord.find_by!(name: "steady_plugin").update_columns(enabled: false)
      described_class.expire_plugin_records!

      expect(look_up).to eq([ [ beta_provider ], %w[beta_plugin] ])
    end

    it "reports a record field another process changed once the shared snapshot expires" do
      PluginRecord.find_by!(name: "steady_plugin").update_columns(disableable: false)
      described_class.expire_plugin_records!

      expect(described_class.all_plugins.find { |manifest| manifest.name == "steady_plugin" }.disableable).to be(false)
    end

    it "follows beta mode turned off elsewhere" do
      AppSetting.current.update_columns(beta_mode_enabled: false)
      # A later request starts without this one's beta-mode answer.
      described_class.clear_beta_mode_cache!

      expect(look_up).to eq([ [ steady_provider ], %w[steady_plugin] ])
    end

    it "hands out a plugin registered after the answer was kept" do
      late_provider = Class.new { include Syrus::Plugin::Callbacks }
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "late_plugin", version: "1.0.0", provides: { callbacks: late_provider })

      expect(look_up).to eq([ [ steady_provider, beta_provider, late_provider ], %w[steady_plugin beta_plugin late_plugin] ])
    end

    it "reads this thread's own uncommitted disable, and drops it with the rollback" do
      ActiveRecord::Base.transaction do
        PluginRecord.find_by!(name: "steady_plugin").update!(enabled: false)

        expect(look_up).to eq([ [ beta_provider ], %w[beta_plugin] ])
        raise ActiveRecord::Rollback
      end

      expect(look_up).to eq([ [ steady_provider, beta_provider ], %w[steady_plugin beta_plugin] ])
    end

    it "still asks plugin health on every lookup" do
      health = described_class.health
      allow(described_class).to receive(:health_for).and_return(health)
      allow(health).to receive(:healthy?).and_call_original
      allow(health).to receive(:healthy?).with("steady_plugin").and_return(false)

      expect(look_up.first).to eq([ beta_provider ])
    end
  end

  describe "health-gated providers" do
    let(:provider) do
      Class.new { include Syrus::Plugin::Callbacks }
    end

    it "withholds providers from a plugin whose hard dependency is missing" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "dependent", version: "1.0.0", depends_on: [ "absent" ],
        provides: { callbacks: provider }
      )

      expect(described_class.providers_for(:callbacks)).not_to include(provider)
      expect(described_class.health.status("dependent").state).to eq(:degraded)
    end

    it "activates providers once the dependency is registered" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "dependent", version: "1.0.0", depends_on: [ "base" ],
        provides: { callbacks: provider }
      )
      expect(described_class.providers_for(:callbacks)).not_to include(provider)

      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "base", version: "1.0.0")

      expect(described_class.providers_for(:callbacks)).to include(provider)
      expect(described_class.health.status("dependent").state).to eq(:ok)
    end

    it "withholds providers from plugins in a dependency cycle" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "a", version: "1.0.0", depends_on: [ "b" ],
        provides: { callbacks: provider }
      )
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "b", version: "1.0.0", depends_on: [ "a" ])

      expect(described_class.providers_for(:callbacks)).not_to include(provider)
      expect(described_class.health.status("a").state).to eq(:cycle)
    end

    it "reports unhealthy plugins without raising" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "dependent", version: "1.0.0", depends_on: [ "absent" ])
      logger = instance_double(Logger, error: nil)

      expect { described_class.report_health!(logger: logger) }.not_to raise_error
      expect(logger).to have_received(:error).with(/dependent is degraded: requires absent/)
    end
  end

  # The registry consults beta mode once per manifest, inside loops over every
  # bundled plugin, so an uncached read here is multiplied by the plugin count
  # on every request and every example. These specs pin the two properties
  # that make caching it safe.
  describe ".beta_mode_enabled?" do
    # Any read of app_settings: a load of the row or a pick of one column.
    def count_app_setting_loads
      count = 0
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        count += 1 if payload[:name].to_s.start_with?("AppSetting ") && !payload[:cached]
      end
      yield
      count
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it "loads the setting once however many times the registry consults it" do
      # Let unrelated per-example lazy initialization settle before the
      # counting window opens: the performance-logging SQL subscriber loads
      # Feature's enabled cache on the example's first statement, and that
      # reads app_settings too. It happens inside this method's own call, so
      # it cannot be told apart by the caller.
      AppSetting.current
      described_class.clear_beta_mode_cache!

      expect(count_app_setting_loads { described_class.beta_mode_enabled? }).to be_positive
      expect(count_app_setting_loads { 25.times { described_class.beta_mode_enabled? } }).to be_zero
    end

    # Every experimental manifest in every registry lookup asks; only a miss
    # needs the schema checks in front of the read.
    it "answers from the memo without consulting the schema" do
      AppSetting.current.update!(beta_mode_enabled: true)
      described_class.clear_beta_mode_cache!
      expect(described_class.beta_mode_enabled?).to be(true)

      allow(AppSetting).to receive(:table_exists?).and_raise("schema consulted")

      expect(described_class.beta_mode_enabled?).to be(true)
    end

    it "reads the flag without loading the settings row" do
      AppSetting.current.update!(beta_mode_enabled: true)
      described_class.clear_beta_mode_cache!
      loaded = []
      subscriber = ActiveSupport::Notifications.subscribe("instantiation.active_record") do |*, payload|
        loaded << payload[:class_name]
      end

      expect(described_class.beta_mode_enabled?).to be(true)
      expect(loaded).not_to include("AppSetting")
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it "rechecks a stale negative app settings table lookup" do
      AppSetting.current.update!(beta_mode_enabled: true)
      allow(AppSetting).to receive(:table_exists?).and_return(false, true)
      described_class.clear_beta_mode_cache!

      expect(described_class.beta_mode_enabled?).to be(true)
    end

    # Independent of query counting, and the property the caching actually
    # has to hold: the answer comes from the memo until something drops it.
    it "answers from the memo until it is cleared" do
      AppSetting.current.update!(beta_mode_enabled: false)
      described_class.clear_beta_mode_cache!
      expect(described_class.beta_mode_enabled?).to be(false)

      # update_all bypasses the AppSetting callback that drops the memo, so
      # the registry should still be answering from it.
      AppSetting.where(singleton_key: AppSetting::SINGLETON_KEY).update_all(beta_mode_enabled: true)
      expect(described_class.beta_mode_enabled?).to be(false)

      described_class.clear_beta_mode_cache!
      expect(described_class.beta_mode_enabled?).to be(true)
    end

    # The invalidation hook on AppSetting fires on save rather than on commit
    # for exactly this reason: transactional tests never commit, so an
    # after_commit hook would leave the toggled flag invisible to the registry
    # for the rest of the example that toggled it.
    it "observes a change that has been saved but not committed" do
      AppSetting.current.update!(beta_mode_enabled: false)
      described_class.clear_beta_mode_cache!
      expect(described_class.beta_mode_enabled?).to be(false)

      AppSetting.current.update!(beta_mode_enabled: true)

      expect(described_class.beta_mode_enabled?).to be(true)
    end

    it "gates an experimental plugin on the current flag after the cache was warmed" do
      AppSetting.current.update!(beta_mode_enabled: false)
      described_class.register(disableable: true, requires_syrus: nil, name: "cold_experimental_plugin", version: "1.0.0", experimental: true, default_enabled: false)
      expect(PluginRecord.find_by!(name: "cold_experimental_plugin").enabled).to be(false)

      AppSetting.current.update!(beta_mode_enabled: true)
      described_class.register(disableable: true, requires_syrus: nil, name: "warm_experimental_plugin", version: "1.0.0", experimental: true, default_enabled: false)

      expect(PluginRecord.find_by!(name: "warm_experimental_plugin").enabled).to be(false)
    end
  end

  describe ".restore" do
    let(:direct_provider) { Object.new }

    it "moves no generation when the registry already holds the snapshot" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "kept_plugin", version: "1.0.0")
      snapshot = described_class.snapshot

      expect { described_class.restore(snapshot) }.not_to change(described_class, :generation)
      expect(described_class.registered_names).to eq([ "kept_plugin" ])
    end

    it "takes the registry back to a snapshot it has moved away from" do
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "kept_plugin", version: "1.0.0")
      snapshot = described_class.snapshot
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "later_plugin", version: "1.0.0")

      expect { described_class.restore(snapshot) }.to change(described_class, :generation)
      expect(described_class.registered_names).to eq([ "kept_plugin" ])
    end

    it "drops a direct provider registered since the snapshot" do
      snapshot = described_class.snapshot
      described_class.register_direct(:input_source, direct_provider)

      described_class.restore(snapshot)

      expect(described_class.providers_for(:input_source)).not_to include(direct_provider)
    end

    it "counts a point read since the snapshot, and so left empty, as unchanged" do
      snapshot = described_class.snapshot
      described_class.providers_for(:input_source)

      expect { described_class.restore(snapshot) }.not_to change(described_class, :generation)
    end
  end

  describe ".eager_load_skippable_plugin_names" do
    it "withholds app code for a quarantined manifest even when its record cannot be disabled" do
      described_class.record_load_failure(
        name: "broken_plugin", state: :quarantined, message: "safe mode", external: true
      )

      expect(described_class.eager_load_skippable_plugin_names).to include("broken_plugin")
    end
  end
end
