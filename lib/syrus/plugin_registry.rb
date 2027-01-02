module Syrus
  class PluginRegistry
    EXTENSION_POINTS = %i[
      agent_provider
      approval_provider
      chat_provider
      mcp_tool_set
      mcp_run_context_contributor
      input_source
      preview_provider
      admin_page
      repo_page_tab
      sidebar_page
      chat_mcp_tool_set
      chat_media_source
      chat_payload_contributor
      chat_job_status_extension
      chat_prompt_injector
      chat_turn_orientation
      chat_workspace_lifecycle
      chat_turn_lifecycle
      chat_turn_finalizer
      chat_queue_promotion_gate
      source_control_provider
      artifact_renderer
      grader_failure_summarizer
      callbacks
      platform_delivery
      grader_input_materializer
      workspace_tab
      ui_slot
      domain_subscriber
      step_environment
      workflow_kinds
      job_origin
      mentionable
      chat_identity_provider
      preview_panel_viewer
      preview_panel_retention
      repository_recommendation
      memory_store
      test_evidence
      runtime_session_provider
      worker_capability_probe
      retention_policy
      repository_content_provider
      execution_backend
      workflow_artifact_contributor
      speech_to_text_provider
      purge_contributor
      workspace_git_transport
      slug_type
      action_provider
      navigation_provider
      permission_provider
      problem_provider
      repository_configuration
      backup_artifact_source
      backup_destination
      work_gate
      repair_classifier
      system_alert_provider
      line_coverage_provider
      skill
      base_branch_health
      sign_in_provider
    ].freeze

    # Qualified points hosted by the workflow kernel rather than by an
    # installable plugin. They use the same federated lookup and contribution
    # lifetime rules as plugin-hosted points without manufacturing a "core"
    # plugin record in the operator inventory.
    CORE_HOSTED_EXTENSION_POINTS = Set.new(%w[
      workflow:judge
      workflow:post_implementation
      workflow:post_pr
    ]).freeze

    # Kept with EXTENSION_POINTS so adding a capability also requires explaining
    # when a plugin author should use it. Generated authoring documentation
    # consumes these descriptions directly.
    EXTENSION_POINT_DESCRIPTIONS = {
      agent_provider: "Runs implementation and review agents and publishes the models and configuration options the host may offer.",
      approval_provider: "Supplies an external approval source that can satisfy host authorization decisions.",
      chat_provider: "Runs interactive chat turns and reports their text, usage, session, and process outcomes.",
      mcp_tool_set: "Adds MCP tools available to workflow agents, subject to the host's run context and authorization checks.",
      mcp_run_context_contributor: "Adds bounded plugin-owned context to the MCP sidecar environment for a workflow run.",
      input_source: "Polls an external system for new work and converts stable source records into Syrus inputs.",
      preview_provider: "Starts, inspects, and stops a repository preview using the provider's supported runtime.",
      admin_page: "Registers a plugin-owned page in the administrative SPA and its navigation metadata.",
      repo_page_tab: "Registers a plugin-owned tab on repository detail pages, scoped to the current repository and user.",
      sidebar_page: "Registers a plugin-owned application page and its sidebar navigation entry.",
      chat_mcp_tool_set: "Adds MCP tools available in interactive chat, subject to chat context and authorization checks.",
      chat_media_source: "Resolves plugin-owned media references so chat messages can present supported attachments.",
      chat_payload_contributor: "Adds bounded plugin-owned fields to chat bootstrap and update payloads.",
      chat_job_status_extension: "Adds plugin-owned status details and actions to Job representations shown in chat.",
      chat_prompt_injector: "Contributes bounded instructions or context specifically to interactive chat prompts.",
      chat_turn_orientation: "Supplies the initial orientation material used to frame an interactive chat turn.",
      chat_workspace_lifecycle: "Prepares and cleans up plugin-owned resources attached to a chat workspace.",
      chat_turn_lifecycle: "Observes or augments documented lifecycle stages around each interactive chat turn.",
      chat_turn_finalizer: "Performs plugin-owned finalization after a chat turn has produced its result.",
      chat_queue_promotion_gate: "May prevent a queued chat message from being promoted while plugin-owned state makes the chat inactive.",
      source_control_provider: "Implements repository-host operations such as issues, pull requests, reviews, and credentials for one source-control service.",
      artifact_renderer: "Turns a supported workflow artifact into a bounded human-readable representation.",
      grader_failure_summarizer: "Converts provider-specific grader failures into concise normalized explanations.",
      callbacks: "Receives documented plugin lifecycle callbacks for boot, shutdown, enablement, ticks, metrics, and reversible effects.",
      platform_delivery: "Publishes or deploys built artifacts through a plugin-owned delivery platform.",
      grader_input_materializer: "Materializes additional immutable inputs required by distributed grader execution.",
      workspace_tab: "Registers a plugin-owned tab in the live workflow workspace UI.",
      ui_slot: "Registers a plugin-owned component for one of the host's named UI insertion slots.",
      domain_subscriber: "Subscribes plugin handlers to documented domain events emitted by the host.",
      step_environment: "Contributes environment variables or setup context to supported workflow step executions.",
      workflow_kinds: "Registers plugin-owned Job, Workflow trigger, Step, and WorkDefinition kinds with their handlers.",
      job_origin: "Describes and renders a plugin-owned source from which Jobs may originate.",
      mentionable: "Adds a plugin-owned entity that users and agents can address through mentions.",
      chat_identity_provider: "Supplies plugin-owned participant identities and presentation metadata for chat.",
      line_coverage_provider: "Supplies per-line coverage evidence for reviewed diffs, the latest default-branch file coverage, and agent-prompt context.",
      skill: "Contributes built-in skills, each a named instruction set resolved like the host's own built-in skills.",
      preview_panel_viewer: "Renders a supported content type inside the repository preview panel.",
      preview_panel_retention: "Decides which plugin-owned preview resources remain available and when they expire.",
      repository_recommendation: "Produces evidence-backed plugin recommendations for a repository.",
      memory_store: "Stores and retrieves durable agent memory through a plugin-owned backend.",
      test_evidence: "Extracts normalized test results and evidence from a supported test runner or artifact.",
      runtime_session_provider: "Creates and manages a long-lived plugin-owned runtime session used by agent work.",
      worker_capability_probe: "Detects a worker capability and reports normalized values used for placement decisions.",
      retention_policy: "Contributes expiry and cleanup policy for a plugin-owned or extensible host record type.",
      repository_content_provider: "Resolves immutable repository revisions and reads trees, files, changes, refs, and history from one backend.",
      execution_backend: "Claims eligible command executions and runs them with provider-specific isolation or remote infrastructure.",
      workflow_artifact_contributor: "Collects additional plugin-owned artifacts from a completed workflow run.",
      speech_to_text_provider: "Transcribes supported audio input and returns normalized text and metadata.",
      purge_contributor: "Enumerates and removes plugin-owned resources during repository or account purges.",
      workspace_git_transport: "Provides clone and fetch transport for workflow workspaces backed by a supported repository source.",
      slug_type: "Defines parsing, lookup, and presentation for a plugin-owned canonical identifier type.",
      action_provider: "Discovers authorized commands and looks up eligible action targets.",
      navigation_provider: "Discovers navigation targets and resolves stable identities in authorized batches.",
      permission_provider: "Declares plugin capabilities, resource scopes, presets, authorization adapters, and permission migrations.",
      problem_provider: "Detects and describes a plugin-owned class of actionable repository or workflow problems.",
      repository_configuration: "Declares and validates plugin-owned repository configuration read from the supported configuration file.",
      backup_artifact_source: "Provides sealed backup artifacts for validation, pinning, streaming, and replication tracking.",
      backup_destination: "Replicates sealed backup artifacts to a plugin-owned offsite destination and reports their remote state.",
      work_gate: "May veto workflow or WorkUnit starts, and declares whether that veto also applies to landing.",
      repair_classifier: "Classifies failed Run or Workflow evidence for generic repair machinery.",
      system_alert_provider: "Contributes redacted operational alerts for administrators and configured outbound delivery.",
      base_branch_health: "Tracks base-branch health and repair for core's dispatcher, landing, polling and CI-repair code, which otherwise assume nothing is known.",
      sign_in_provider: "Starts external sign-in redirects and verifies callbacks while the host retains ownership of users, sessions, CSRF, and identity linking."
    }.freeze

    # Lambdas defer constant resolution until call time (autoload-friendly).
    INTERFACE_FOR = {
      agent_provider:          -> { Syrus::Plugin::AgentProvider },
      approval_provider:       -> { Syrus::Plugin::ApprovalProvider },
      chat_provider:           -> { Syrus::Plugin::ChatProvider },
      mcp_tool_set:            -> { Syrus::Plugin::McpToolSet },
      mcp_run_context_contributor: -> { Syrus::Plugin::McpRunContextContributor },
      input_source:            -> { Syrus::Plugin::InputSource },
      preview_provider:        -> { Syrus::Plugin::PreviewProvider },
      admin_page:              -> { Syrus::Plugin::AdminPage },
      repo_page_tab:           -> { Syrus::Plugin::RepoPageTab },
      sidebar_page:            -> { Syrus::Plugin::SidebarPage },
      chat_mcp_tool_set:       -> { Syrus::Plugin::ChatMcpToolSet },
      chat_media_source:       -> { Syrus::Plugin::ChatMediaSource },
      chat_payload_contributor: -> { Syrus::Plugin::ChatPayloadContributor },
      chat_job_status_extension: -> { Syrus::Plugin::ChatJobStatusExtension },
      chat_prompt_injector:    -> { Syrus::Plugin::ChatPromptInjector },
      chat_turn_orientation:   -> { Syrus::Plugin::ChatTurnOrientation },
      chat_workspace_lifecycle: -> { Syrus::Plugin::ChatWorkspaceLifecycle },
      chat_turn_lifecycle: -> { Syrus::Plugin::ChatTurnLifecycle },
      chat_turn_finalizer:     -> { Syrus::Plugin::ChatTurnFinalizer },
      chat_queue_promotion_gate: -> { Syrus::Plugin::ChatQueuePromotionGate },
      source_control_provider: -> { Syrus::Plugin::SourceControlProvider },
      artifact_renderer:       -> { Syrus::Plugin::ArtifactRenderer },
      grader_failure_summarizer: -> { Syrus::Plugin::GraderFailureSummarizer },
      callbacks:               -> { Syrus::Plugin::Callbacks },
      platform_delivery:       -> { Syrus::Plugin::PlatformDelivery },
      grader_input_materializer: -> { Syrus::Plugin::GraderInputMaterializer },
      workspace_tab:           -> { Syrus::Plugin::WorkspaceTab },
      ui_slot:                 -> { Syrus::Plugin::UiSlot },
      domain_subscriber:       -> { Syrus::Plugin::DomainSubscriber },
      step_environment:        -> { Syrus::Plugin::StepEnvironment },
      workflow_kinds:          -> { Syrus::Plugin::WorkflowKinds },
      job_origin:              -> { Syrus::Plugin::JobOrigin },
      mentionable:              -> { Syrus::Plugin::Mentionable },
      chat_identity_provider:     -> { Syrus::Plugin::ChatIdentityProvider },
      line_coverage_provider:  -> { Syrus::Plugin::LineCoverageProvider },
      skill:                   -> { Syrus::Plugin::Skill },
      preview_panel_viewer:    -> { Syrus::Plugin::PreviewPanelViewer },
      preview_panel_retention: -> { Syrus::Plugin::PreviewPanelRetention },
      repository_recommendation: -> { Syrus::Plugin::RepositoryRecommendation },
      test_evidence:           -> { Syrus::Plugin::TestEvidence },
      memory_store:            -> { Syrus::Plugin::MemoryStore },
      runtime_session_provider: -> { Syrus::Plugin::RuntimeSessionProvider },
      worker_capability_probe: -> { Syrus::Plugin::WorkerCapabilityProbe },
      retention_policy:        -> { Syrus::Plugin::RetentionPolicy },
      repository_content_provider: -> { Syrus::Plugin::RepositoryContentProvider },
      execution_backend:      -> { Syrus::Plugin::ExecutionBackend },
      workflow_artifact_contributor: -> { Syrus::Plugin::WorkflowArtifactContributor },
      speech_to_text_provider:  -> { Syrus::Plugin::SpeechToTextProvider },
      purge_contributor:       -> { Syrus::Plugin::PurgeContributor },
      workspace_git_transport: -> { Syrus::Plugin::WorkspaceGitTransport },
      slug_type:               -> { Syrus::Plugin::SlugType },
      action_provider:         -> { Syrus::Host::Actions },
      navigation_provider:     -> { Syrus::Host::Navigation },
      permission_provider:     -> { Syrus::Plugin::PermissionProvider },
      problem_provider:          -> { Syrus::Plugin::ProblemProvider },
      repository_configuration: -> { Syrus::Plugin::RepositoryConfiguration },
      backup_artifact_source:  -> { Syrus::Plugin::BackupArtifactSource },
      backup_destination:      -> { Syrus::Plugin::BackupDestination },
      work_gate:               -> { Syrus::Plugin::WorkGate },
      repair_classifier:       -> { Syrus::Plugin::RepairClassifier },
      system_alert_provider:   -> { Syrus::Plugin::SystemAlertProvider },
      base_branch_health:      -> { Syrus::Plugin::BaseBranchHealth },
      sign_in_provider:        -> { Syrus::Plugin::SignInProvider }
    }.freeze

    RegistrationError = Class.new(StandardError)
    # How long a process may answer enablement reads from its last read of
    # plugin_records. A commit to a PluginRecord clears this process's copy at
    # once (PluginRecord's after_commit), so only other processes wait the TTL
    # out. The test environment keeps the same TTL: a zero TTL there re-read
    # the whole table on every registry lookup, dozens of times per example,
    # and hid the staleness every other process sees in production. The spec
    # harness instead drops a copy an example read for itself, because rolling
    # the example's transaction back runs no commit callback.
    PLUGIN_RECORD_CACHE_TTL = 5.seconds

    # Plugin enablement could not be read. Raised instead of guessing: treating
    # installed plugins as enabled could switch on one the operator disabled
    # (formal/SyrusModel/EnablementRead.lean).
    EnablementUnavailable = Class.new(StandardError)
    ENABLEMENT_READ_ATTEMPTS = 3
    ENABLEMENT_RETRY_DELAYS = [ 0.05, 0.2 ].freeze

    # Distinct answers a generation-keyed cache keeps for one generation
    # (different enabled sets or locales) before it starts over.
    GENERATION_CACHE_LIMIT = 64

    @mutex            = Mutex.new
    @generation       = 0
    @plugin_name_cache = {}.compare_by_identity
    @plugins          = []
    @direct_providers = Hash.new { |h, k| h[k] = [] }
    @conformance_cache = {}
    @health_cache = {}
    @enablement_view = nil
    @plugin_record_cache_mutex = Mutex.new
    @plugin_record_cache_builds = 0

    # Which registered plugins one lookup found enabled, and the registry
    # generation, plugin-record snapshot and beta-mode answer it read to find
    # out. See enablement_view.
    EnablementView = Struct.new(
      :generation, :snapshot, :reads_beta_mode, :beta_mode, :plugins, :records,
      :enabled, :enabled_names, :by_priority, :annotated, :capability_providers
    )
    private_constant :EnablementView

    class << self
      # Called by plugin gem engine initializers. Release posture is deliberately
      # required so an omission cannot silently acquire a product default.
      def register(name: nil, version: nil, default_enabled:, disableable:, experimental:, requires_syrus:, provides: {}, family_provides: [], declarations: {}, display_name: nil, display_name_i18n_key: nil, description: nil, description_i18n_key: nil, long_description: nil, long_description_i18n_key: nil, homepage: nil, icon_url: nil, category: nil, home_queue: :default, tick_interval: nil, config_schema: [], depends_on: [], optionally_depends_on: [], conflicts_with: [], links: [], metrics: [], credential_types: [], credential_type_names: [], prepare_priority: 100, hosts: [], events: {}, external: nil, loaded: true, plugin_root: nil, cli_commands: [], **metadata)
        validate_provides!(provides)
        events = normalize_events!(events)
        validate_core_event_name_uniqueness!(events)
        validate_author!(metadata[:author])
        validate_category!(category)
        validate_release_posture!(default_enabled:, disableable:, experimental:)
        validate_experimental_default!(name, experimental, default_enabled)
        links = normalize_links!(links)
        credential_types = normalize_credential_types!(
          plugin_name: name,
          credential_types: credential_types,
          credential_type_names: credential_type_names
        )
        validation_errors = []
        declarations, declaration_errors = Syrus::Plugin::Declarations.sanitize(name, declarations)
        validation_errors.concat(declaration_errors)
        validation_errors.concat(Syrus::Plugin::Declarations.semantic_errors(name, declarations))
        begin
          cli_commands = Syrus::Plugin::CliCommand.normalize_all(plugin: name, declarations: cli_commands)
        rescue Syrus::Plugin::CliCommand::ValidationError => e
          cli_commands = []
          validation_errors << e.message
        end

        registered = nil
        @mutex.synchronize do
          previous = @plugins.find { |manifest| manifest.name == name }
          external = previous&.external if external.nil?
          plugin_root ||= previous&.plugin_root
          if previous&.external && previous.metadata.to_h.key?(:plugin_host_surface_scan)
            metadata = { plugin_host_surface_scan: previous.metadata.to_h[:plugin_host_surface_scan], **metadata }
          end
          # Registration runs on every `to_prepare`, so re-registering a name
          # replaces the previous manifest rather than appending a second one.
          # It has to happen before the uniqueness checks, or a plugin would
          # collide with its own prior registration on the first reload.
          @plugins.reject! { |manifest| manifest.name == name }
          @generation += 1
          @plugin_name_cache.clear

          validate_plugin_event_name_uniqueness!(events, plugin_name: name)
          validate_mcp_tool_name_uniqueness!(provides)
          validate_workspace_tab_id_uniqueness!(provides)
          validate_credential_type_name_uniqueness!(credential_types, plugin_name: name)
          registered = Syrus::Plugin::Manifest.new(
            name:            name,
            display_name:    display_name,
            display_name_i18n_key: display_name_i18n_key,
            version:         version,
            provides:        provides,
            family_provides: family_provides,
            declarations:    declarations,
            metadata:        metadata,
            description:     description,
            description_i18n_key: description_i18n_key,
            long_description: long_description,
            long_description_i18n_key: long_description_i18n_key,
            homepage:        homepage,
            icon_url:        icon_url,
            default_enabled: default_enabled,
            disableable:     disableable,
            experimental:     experimental,
            category:        category,
            home_queue:      home_queue,
            tick_interval:   tick_interval,
            config_schema:   config_schema,
            depends_on:      Array(depends_on).map(&:to_s),
            optionally_depends_on: Array(optionally_depends_on).map(&:to_s),
            conflicts_with:  Array(conflicts_with).map(&:to_s),
            links:           links,
            metrics:         Array(metrics).map { |metric| metric.to_h.stringify_keys },
            credential_types: credential_types,
            prepare_priority: prepare_priority,
            hosts:           Array(hosts),
            events:          events,
            requires_syrus:  requires_syrus,
            external:        external || false,
            loaded:          loaded,
            plugin_root:     plugin_root,
            cli_commands:    cli_commands,
            validation_errors: validation_errors
          )
          @plugins << registered
        end

        begin
          return unless defined?(PluginRecord)

          upsert_plugin_record!(
            name: name,
            default_enabled: default_enabled,
            disableable: disableable,
            experimental: experimental,
            metadata: record_manifest_metadata(registered)
          )
        rescue ActiveRecord::ActiveRecordError, EnablementUnavailable
          # Table/database not available (e.g. asset precompile or
          # db:schema:load in progress). Ignore - the registry operates in
          # memory; the DB record will be created on first boot with DB access.
        end
      end

      def replace_direct_actions(previous, providers)
        return if previous == providers

        @mutex.synchronize do
          @direct_providers[:action_provider] = (@direct_providers[:action_provider] - previous) | providers
        end
        bump_generation!
      end

      # Registers a provider instance for a lightweight extension point without
      # creating a plugin manifest.
      def register_direct(extension_point, provider)
        ep = extension_point.to_sym
        unless EXTENSION_POINTS.include?(ep)
          raise ArgumentError, "Unknown extension point: #{extension_point.inspect}. Valid: #{EXTENSION_POINTS.inspect}"
        end
        @mutex.synchronize { @direct_providers[ep] << provider }
        bump_generation!
      end

      # Returns provider classes (manifest) and provider instances (direct) for
      # the given extension point that belong to currently-enabled plugins.
      # Falls back to all registered plugins when the plugin_records table
      # doesn't exist yet.
      # Points a plugin hosts for other plugins, e.g. "test_insights:parser".
      # Known while the host is *registered*; a disabled host yields no
      # providers rather than making the name invalid, so a consumer asking
      # about a disabled plugin's point gets [] instead of an exception.
      # Providers for a plugin-hosted point. Withheld when the *host* is
      # disabled as well as when the contributor is: a point only exists while
      # whoever offers it does.
      def hosted_providers_for(extension_point)
        providers_with_owner_for(extension_point).map(&:last)
      end

      # [plugin_name, provider] pairs for a plugin-hosted point
      # ("<host>:<point>"), for registries that must know which plugin
      # contributed each entry. The same callable rule as providers_for:
      # enabled *and* healthy, for the host and for each contributor. A host
      # degrades a malformed contributor through add_validation_error, which
      # must then stop it contributing (formal/SyrusModel/EffectHealth.lean).
      # Public Host API, so plugin-side registries never fall back to reading
      # manifests with enabled? alone.
      def providers_with_owner_for(extension_point)
        key = extension_point.to_s
        raise ArgumentError, "providers_with_owner_for takes a plugin-hosted point (\"<host>:<point>\"), got #{key.inspect}" unless key.include?(":")

        host_name = key.split(":", 2).first
        # Read before all_plugins takes its snapshot; see health_for.
        snapshot_generation = generation
        plugins = all_plugins
        enabled = plugins.select(&:enabled?)
        health = health_for(plugins, enabled_names: enabled.map(&:name), generation: snapshot_generation)
        live = enabled.select { |manifest| health.registrations_healthy?(manifest.name) }

        core_hosted = CORE_HOSTED_EXTENSION_POINTS.include?(key)
        host = live.find { |manifest| manifest.name == host_name }
        return [] if host.nil? && !core_hosted

        # The host must actually declare the point. Without this any
        # "<plugin>:<anything>" would silently resolve, and the declared
        # surface the boundary audit reasons about would stop meaning
        # anything.
        return [] unless core_hosted || host.hosted_extension_points.include?(key)

        live.flat_map do |manifest|
          Array(manifest.provides[key] || manifest.provides[key.to_sym]).compact.map { |provider| [ manifest.name, provider ] }
        end
      end

      def hosted_extension_points
        CORE_HOSTED_EXTENSION_POINTS |
          @mutex.synchronize { @plugins.dup }.flat_map(&:hosted_extension_points).to_set
      end

      # Plugin-hosted extension points own their contracts. They use this seam
      # to reject malformed contributions without preventing Syrus from
      # booting; the contributor becomes degraded in the ordinary health UI.
      #
      # A new error changes the registered manifest, so it moves the
      # generation like any other registration change: health is cached per
      # generation, and the degraded contributor must stop contributing at once
      # (formal/SyrusModel/EffectHealth.lean). Repeating an error it already
      # carries changes nothing and leaves every cache in place.
      def add_validation_error(plugin_name, message)
        @mutex.synchronize do
          index = @plugins.index { |manifest| manifest.name == plugin_name.to_s }
          return if index.nil?

          manifest = @plugins[index]
          errors = (manifest.validation_errors + [ message.to_s ]).uniq
          next if errors == manifest.validation_errors

          @plugins[index] = manifest.with(validation_errors: errors)
          @generation += 1
          @plugin_name_cache.clear
        end
      end

      def registered_events
        @mutex.synchronize { @plugins.dup }.each_with_object({}) do |manifest, registered|
          registered.merge!(manifest.events)
        end
      end

      def extension_point?(name)
        key = name.to_s
        return true if EXTENSION_POINTS.include?(key.to_sym)

        key.include?(":") && hosted_extension_points.include?(key)
      end

      # Plugins that are on now, or have been on at some point on this
      # instance. Backed by plugin_records.ever_enabled, which the model stamps
      # whenever a record is saved enabled.
      def ever_enabled_plugin_names
        plugins = @mutex.synchronize { @plugins.dup }
        return Set.new if plugins.empty?

        records = records_for(plugins)
        plugins.select { |manifest|
          record = records[manifest.name]
          plugin_enabled?(manifest, record) || record&.ever_enabled?
        }.map(&:name).to_set
      end

      # Plugins whose code may be left out of the eager load: installed,
      # switchable, and currently off.
      #
      # Fails open on any database trouble -- an unreadable plugin_records
      # table means "eager load everything", never "silently ship less code".
      def eager_load_skippable_plugin_names
        plugins = @mutex.synchronize { @plugins.dup }
        return [] if plugins.empty?

        records = records_for(plugins)
        plugins.reject { |manifest| manifest.loaded && plugin_enabled?(manifest, records[manifest.name]) }.map(&:name)
      rescue StandardError => e
        Rails.logger.warn("[PluginRegistry] eager-load skip disabled: #{e.class}: #{e.message}") if defined?(Rails.logger)
        []
      end

      def providers_for(extension_point)
        return hosted_providers_for(extension_point) if extension_point.to_s.include?(":")

        ep = extension_point.to_sym
        unless EXTENSION_POINTS.include?(ep)
          raise ArgumentError, "Unknown extension point: #{extension_point.inspect}. Valid: #{EXTENSION_POINTS.inspect}"
        end

        manifest_providers = performance_phase("plugin_registry.providers_for", extension_point: ep) do
          plugins, snapshot_generation = performance_phase("plugin_registry.providers_for.snapshot", extension_point: ep) do
            registered_snapshot
          end

          view = performance_phase("plugin_registry.providers_for.records", extension_point: ep, plugin_count: plugins.size) do
            enablement_view(plugins, snapshot_generation)
          end
          if view.nil?
            conformance = conformance_for(plugins) if Syrus::Plugin::LegacyBridge.mapping_for(ep)
            sort_by_prepare_priority(plugins).flat_map do |manifest|
              Array(manifest.provides[ep]) +
                Syrus::Plugin::LegacyBridge.providers_for_manifest(manifest, ep, conformance:) +
                Syrus::Plugin::Declarations.providers_for_manifest(manifest, ep)
            end
          else
            performance_phase("plugin_registry.providers_for.filter", extension_point: ep, plugin_count: plugins.size) do
              bridge_mapping = Syrus::Plugin::LegacyBridge.mapping_for(ep)
              conformance = conformance_for(view.enabled) if bridge_mapping

              # Enabled and healthy, in prepare-priority order.
              live_manifests(view).flat_map do |manifest|
                Array(manifest.provides[ep]) +
                  Syrus::Plugin::LegacyBridge.providers_for_manifest(manifest, ep, conformance:) +
                  Syrus::Plugin::Declarations.providers_for_manifest(manifest, ep)
              end
            end
          end
        end

        direct = @mutex.synchronize { @direct_providers[ep].dup }
        manifest_providers + direct
      end

      # Every provider of one legacy extension point declared by one manifest,
      # legacy registrations first and family declarations adapted by the
      # bridge. Not enablement-filtered: lifecycle events such as on_disable
      # must still reach a plugin that was just turned off.
      def manifest_providers_for(manifest, extension_point)
        ep = extension_point.to_sym
        conformance = conformance_for([ manifest ]) if Syrus::Plugin::LegacyBridge.mapping_for(ep)
        Array(manifest.provides[ep]) +
          Syrus::Plugin::LegacyBridge.providers_for_manifest(manifest, ep, conformance:) +
          Syrus::Plugin::Declarations.providers_for_manifest(manifest, ep)
      end

      # Plugins that declare a point as manifest data and also still register a
      # provider class for it. Migration work, like the family duplicate report.
      def declaration_duplicate_registrations
        Syrus::Plugin::Declarations.duplicates_for(@mutex.synchronize { @plugins.dup })
      end

      def legacy_bridge_duplicate_registrations
        Syrus::Plugin::LegacyBridge.duplicates_for(@mutex.synchronize { @plugins.dup })
      end

      def capability_providers(family, capability)
        definition = Syrus::Plugin::Family.fetch(family)
        capability = capability.to_sym
        raise ArgumentError, "Unknown capability #{capability.inspect} for family #{family.inspect}" unless definition.capabilities.key?(capability)

        plugins, snapshot_generation = registered_snapshot
        view = enablement_view(plugins, snapshot_generation)
        return capability_providers_among(sort_by_prepare_priority(plugins), definition, capability) unless view

        # One view's answer for a capability cannot change: its generation
        # fixes the manifests, direct providers and conformance, and its
        # enabled set the health the answer is filtered by. Dispatch asks for
        # it several times a request, so it is kept with the view and goes
        # when the view does.
        answers = (view.capability_providers ||= {}.compare_by_identity)
        (answers[definition] ||= {})[capability] ||=
          capability_providers_among(live_manifests(view), definition, capability).freeze
      end

      def capability_providers_among(plugins, definition, capability)
        family_providers = capability_providers_from(plugins, definition, capability)
        mapping = definition.legacy_mappings.values.find { |entry| entry.capability == capability }
        return family_providers unless mapping

        # Reuse the already enablement/health-filtered snapshot. Calling
        # providers_for here would repeat the database and health reads on
        # every hot-path family dispatch and would also hand family providers
        # back through the reverse bridge.
        legacy = plugins.flat_map { |manifest| Array(manifest.provides[mapping.extension_point]) }
        legacy.concat(direct_providers_for(mapping.extension_point))
        legacy_providers = legacy.map do |provider|
          key = mapping.adapter.key(provider) if mapping.adapter.respond_to?(:key)
          Syrus::Plugin::LegacyBridge::LegacyCapabilityProvider.new(
            provider:, adapter: mapping.adapter, capability:, key:
          )
        end
        family_providers + legacy_providers
      end
      private :capability_providers_among

      def capability_catalog(family = nil)
        definitions = family ? [ Syrus::Plugin::Family.fetch(family) ] : Syrus::Plugin::Family.all
        plugins = available_capability_plugins
        definitions.flat_map do |definition|
          definition.capabilities.keys.flat_map do |capability|
            capability_providers_from(plugins, definition, capability).map(&:catalog_payload)
          end
        end
      end

      def capability_providers_from(plugins, definition, capability)
        conformance = conformance_for(plugins)
        plugins.flat_map do |manifest|
          next [] unless conformance.conforming?(plugin: manifest.name, family: definition.name)

          manifest.family_provides.filter_map do |declaration|
            next unless declaration.family == definition.name && declaration.capabilities.include?(capability)
            Syrus::Plugin::CapabilityProvider.new(plugin_name: manifest.name, family: definition.name,
              capability:, provider_name: declaration.provider, key: declaration.key, priority: manifest.prepare_priority)
          end
        end
      end
      private :capability_providers_from

      def available_capability_plugins
        plugins, snapshot_generation = registered_snapshot
        # The same enablement read as providers_for: declared defaults before
        # the table exists, retried and then raised on any other read error,
        # never "every installed plugin" (formal/SyrusModel/EnablementRead.lean).
        view = enablement_view(plugins, snapshot_generation)
        view ? live_manifests(view) : sort_by_prepare_priority(plugins)
      end
      private :available_capability_plugins

      def direct_providers_for(extension_point)
        @mutex.synchronize { @direct_providers[extension_point.to_sym].dup }
      end

      def plugin_name_for(provider)
        cached, generation = @mutex.synchronize { [ @plugin_name_cache[provider], @generation ] }
        return cached unless cached.nil?

        provider_class = provider.is_a?(Class) ? provider : provider.class
        plugins = @mutex.synchronize { @plugins.dup }
        plugin_name = plugins.find do |manifest|
          next manifest.name == provider.declaring_plugin if provider.respond_to?(:declaring_plugin) && provider.respond_to?(:declaration?)

          manifest.provides.values.any? do |providers|
            Array(providers).any? { |candidate| candidate.equal?(provider) || candidate == provider_class }
          end || manifest.family_provides.any? do |declaration|
            next true if declaration.provider == provider_class.name

            family_provider = Object.const_get(declaration.provider)
            family_provider.respond_to?(:owns_implementation?) && family_provider.owns_implementation?(provider)
          rescue StandardError, ScriptError
            false
          end
        end&.name

        # Providers are registry-owned classes or singleton objects in normal
        # operation, so retaining the identity is bounded by the registry
        # itself. Do not cache misses: a late registration must become visible
        # even to callers holding the same provider object.
        @mutex.synchronize do
          @plugin_name_cache[provider] = plugin_name if plugin_name && @generation == generation
        end
        plugin_name
      end

      # Returns every definition a tool set can advertise, independent of a
      # particular chat tier or workflow context. Tool-set providers must treat
      # a nil tier/context as an inventory request.
      def all_tool_definitions(tool_set)
        safe_tool_definitions(tool_set)
      end

      def credential_types
        plugins, snapshot_generation = registered_snapshot

        records = enablement_records(plugins)
        live =
          if records.nil?
            plugins
          else
            enabled = plugins.select { |manifest| plugin_enabled?(manifest, records[manifest.name]) }
            health = health_for(plugins, enabled_names: enabled.map(&:name), generation: snapshot_generation)
            enabled.select { |manifest| health.registrations_healthy?(manifest.name) }
          end
        live.flat_map do |manifest|
          Array(manifest.credential_types).map { |entry| entry.merge("plugin" => manifest.name) }
        end
      end

      def credential_type_names
        credential_types.map { |entry| entry.fetch("name") }
      end

      def credential_type_owner(name)
        plugins = @mutex.synchronize { @plugins.dup }
        plugins.find { |manifest| manifest.credential_types.any? { |entry| entry.fetch("name") == name.to_s } }&.name
      end

      def credential_type_name_pattern
        CREDENTIAL_TYPE_NAME_PATTERN
      end

      # Returns a snapshot of all registered manifests, each annotated with the
      # current enabled state from PluginRecord. See enablement_records for a
      # missing table, an asset build, and a database error.
      def all_plugins
        performance_phase("plugin_registry.all_plugins") do
          plugins, snapshot_generation = performance_phase("plugin_registry.all_plugins.snapshot") do
            registered_snapshot
          end

          view = performance_phase("plugin_registry.all_plugins.records", plugin_count: plugins.size) do
            enablement_view(plugins, snapshot_generation)
          end
          if view.nil?
            plugins
          else
            performance_phase("plugin_registry.all_plugins.annotate", plugin_count: plugins.size) do
              annotated_manifests(view).dup
            end
          end
        end
      end

      # Retention applies even if a plugin is disabled during an invocation.
      def private_transcript_tools
        @mutex.synchronize { @plugins.flat_map { |plugin| Array(plugin.metadata[:private_transcript_tools]) }.to_set }
      end

      def registered_names
        @mutex.synchronize { @plugins.map(&:name) }
      end

      # The registered manifest for `name`, without its enabled state. Unlike
      # all_plugins this never reads PluginRecord, so it is safe where only
      # registration (loaded, load_state) matters and the database may be down.
      def registered_manifest(name)
        name = name.to_s
        @mutex.synchronize { @plugins.find { |manifest| manifest.name == name } }
      end

      # Called once boot settles (see config/initializers/plugin_registry.rb) since
      # plugin engine initializer order isn't guaranteed - a plugin's depends_on
      # target may register after the dependent itself. Raises RegistrationError
      # listing every depends_on name that never resolved to a registered plugin;
      # callers decide whether to let that raise or just log it.
      # Health for the current registry contents. `enabled_names` lets callers
      # that have already resolved enablement (providers_for) avoid a second
      # PluginRecord round trip.
      def health(enabled_names: nil)
        plugins, snapshot_generation = registered_snapshot

        if enabled_names.nil?
          records = enablement_records(plugins)
          enabled_names =
            if records.nil?
              plugins.map(&:name)
            else
              plugins.select { |m| plugin_enabled?(m, records[m.name]) }.map(&:name)
            end
        end

        health_for(plugins, enabled_names: enabled_names, generation: snapshot_generation)
      end

      # Reports dependency problems without raising. Boot calls this instead of
      # validate_dependencies! so a misconfigured plugin leaves the instance
      # running -- inert, logged, and fixable from the admin UI -- rather than
      # taking the process down before an operator can reach it.
      def report_health!(logger: Rails.logger)
        unhealthy = health.unhealthy
        return unhealthy if unhealthy.empty?

        unhealthy.each do |status|
          logger&.error("[PluginRegistry] #{status.name} is #{status.state}: #{status.reasons.join('; ')}")
        end

        unhealthy
      end

      # Health depends only on the registered manifests -- fixed for a
      # generation -- on which of them are enabled, and on the locale its
      # reasons are written in. Every provider and capability lookup asks for
      # it, and building it walks each manifest's dependencies, cycles and CLI
      # commands, so a generation keeps the answers it has computed.
      #
      # +generation+ is the one the caller read with its snapshot of +plugins+
      # (or before taking it), never one read now: a registration in between --
      # add_validation_error degrading a contributor mid-lookup -- would
      # otherwise file health worked out from the replaced manifests under the
      # generation that replaced them. Only a still-live generation is stored.
      def health_for(plugins, enabled_names:, generation:)
        # Raw and annotated manifests can share health when their load states
        # agree. An enabled plugin that failed to load cannot contribute.
        key = [ generation, plugins.map(&:name), plugins.map(&:loaded), enabled_names.sort, I18n.locale ]
        cached = @mutex.synchronize { @health_cache[key] }
        return cached if cached

        enabled = plugins.select { |manifest| enabled_names.include?(manifest.name) }
        health = Syrus::PluginHealth.new(plugins, enabled_names: enabled_names, conformance: conformance_for(enabled))
        # Resolved before it is shared, so threads reading the cached instance
        # never race to fill its memoized statuses.
        health.statuses
        @mutex.synchronize { store_for_generation(@health_cache, key, health) if @generation == generation }
        health
      end

      # The registered manifests and the generation they belong to, read
      # together.
      def registered_snapshot = @mutex.synchronize { [ @plugins.dup, @generation ] }
      private :registered_snapshot

      # Which of one generation's manifests are enabled, worked out through
      # enablement_records -- or nil before the database exists, when a
      # lookup uses every plugin. Provider, capability and plugin-list lookups
      # run many times per request, and each one checked every plugin's
      # record again, so the answer is kept for the registry generation,
      # plugin-record snapshot and beta-mode answer it was worked out from:
      # everything plugin_enabled? reads. Health is not part of it: it is
      # asked on every lookup, as before.
      #
      # A lookup reuses it only where it would read nothing new: the shared
      # snapshot is still cached and unexpired, this thread holds no
      # uncommitted plugin record write, and beta mode, if any plugin is
      # experimental, reads the same. Otherwise it reads, as before.
      def enablement_view(plugins, snapshot_generation)
        cached = @mutex.synchronize { @enablement_view }
        return cached if cached && cached.generation == snapshot_generation && enablement_view_current?(cached)

        snapshot = readable_plugin_record_snapshot
        records = enablement_records(plugins)
        return nil if records.nil?

        # The answer plugin_enabled? reads for every experimental plugin.
        reads_beta_mode = plugins.any?(&:experimental?)
        beta_mode = beta_mode_enabled? if reads_beta_mode
        enabled = plugins.select { |manifest| plugin_enabled?(manifest, records[manifest.name]) }.freeze
        view = EnablementView.new(
          generation: snapshot_generation, snapshot:, reads_beta_mode:, beta_mode:,
          plugins: plugins.freeze, records: records.freeze, enabled:,
          enabled_names: enabled.map(&:name).freeze, by_priority: sort_by_prepare_priority(enabled).freeze
        )
        # Kept only if the records came from the snapshot this lookup found
        # cached: one that expired or was cleared meanwhile was read afresh.
        if snapshot && readable_plugin_record_snapshot.equal?(snapshot)
          @mutex.synchronize { @enablement_view = view if @generation == snapshot_generation }
        end
        view
      end
      private :enablement_view

      def enablement_view_current?(view)
        return false unless view.snapshot.equal?(readable_plugin_record_snapshot)

        !view.reads_beta_mode || view.beta_mode == beta_mode_enabled?
      end
      private :enablement_view_current?

      # The shared plugin-record snapshot while answering from it needs no
      # read; nil when the next enablement read would query the table.
      def readable_plugin_record_snapshot
        return nil if uncommitted_plugin_record_write?

        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @plugin_record_cache_mutex.synchronize do
          @plugin_record_cache_by_name if @plugin_record_cache_expires_at.to_f > now
        end
      end
      private :readable_plugin_record_snapshot

      # A view's enabled manifests that are also healthy, in prepare-priority
      # order: what providers_for and capability lookups hand out.
      def live_manifests(view)
        health = health_for(view.plugins, enabled_names: view.enabled_names, generation: view.generation)
        view.by_priority.select { |manifest| health.registrations_healthy?(manifest.name) }
      end
      private :live_manifests

      # Every manifest of a view carrying its enabled state, as all_plugins
      # answers.
      def annotated_manifests(view)
        view.annotated ||= view.plugins.map do |manifest|
          record = view.records[manifest.name]
          record ? manifest_with_record(manifest, record) : manifest.with(enabled: plugin_enabled?(manifest, nil))
        end.freeze
      end
      private :annotated_manifests

      def conformance_for(manifests)
        key = [ generation, manifests.map(&:name).sort ]
        @mutex.synchronize { @conformance_cache[key] } || PerformanceLogging.phase("plugin_registry.capability_conformance", plugin_count: manifests.size) do
          conformance = Syrus::Plugin::Conformance.new(manifests)
          conformance.findings
          @mutex.synchronize do
            store_for_generation(@conformance_cache, key, conformance)
          end
          conformance
        end
      end
      private :conformance_for

      # Generation-keyed caches keep only the live generation's entries.
      # Lookups always ask with the current generation, so an older entry can
      # never be read again; keeping them let a process that moves the
      # generation often -- the spec harness did, several times an example --
      # accumulate them without bound. Called inside @mutex.
      def store_for_generation(cache, key, value)
        live = key.first
        cache.delete_if { |cached_key, _| cached_key.first != live }
        cache.clear if cache.size >= GENERATION_CACHE_LIMIT
        cache[key] = value
      end
      private :store_for_generation

      def record_load_failure(name:, state:, message:, backtrace: [], version: "unknown", external: true, requires_syrus: nil, dependencies: [])
        details = { load_state: state.to_s, load_message: message.to_s, load_backtrace: Array(backtrace).first(12) }
        register(name: name, version: version.to_s, provides: {}, external: external,
          requires_syrus: requires_syrus, depends_on: dependencies, loaded: false,
          default_enabled: false, disableable: false, experimental: false, **details)
      end

      def record_host_surface_scan(name, scan)
        @mutex.synchronize do
          index = @plugins.index { |manifest| manifest.name == name }
          return unless index

          manifest = @plugins.fetch(index)
          metadata = manifest.metadata.to_h.merge(plugin_host_surface_scan: scan)
          @plugins[index] = manifest.with(metadata:)
          @generation += 1
          @plugin_name_cache.clear
        end
      end

      def validate_dependencies!
        plugins = @mutex.synchronize { @plugins.dup }
        names = plugins.map(&:name).to_set

        errors = plugins.flat_map do |manifest|
          Array(manifest.depends_on).reject { |dep_name| names.include?(dep_name) }.map do |dep_name|
            "Plugin #{manifest.name.inspect} declares depends_on: #{dep_name.inspect}, which is not a registered plugin"
          end
        end

        raise RegistrationError, errors.join("; ") if errors.any?
      end

      # Bumped whenever the set of registered or enabled plugins can have
      # changed. Derived caches (Syrus::KindRegistry) key on this instead of a
      # TTL, so invalidation is exact rather than eventually-correct and a
      # zero-TTL test environment does not recompute on every read.
      def generation
        @mutex.synchronize { @generation }
      end

      def bump_generation!
        @mutex.synchronize do
          @generation += 1
          @plugin_name_cache.clear
        end
      end

      def reset!
        @mutex.synchronize do
          @plugins = []
          @direct_providers = Hash.new { |h, k| h[k] = [] }
          @plugin_name_cache.clear
          @generation += 1
        end
        Syrus::Installer.reset!
        clear_plugin_record_cache!
      end

      Snapshot = Data.define(:plugins, :direct_providers)

      # Set once at boot in the test environment; see
      # config/initializers/plugin_registry.rb.
      attr_accessor :boot_snapshot


      # Captures the current registry contents so they can be restored later.
      # The test harness snapshots once after boot - when every bundled plugin
      # engine has self-registered - and restores before each example, so specs
      # never need a hand-maintained list of bundled plugins.
      def snapshot
        @mutex.synchronize do
          Snapshot.new(
            plugins:          @plugins.dup,
            direct_providers: @direct_providers.transform_values(&:dup)
          )
        end
      end

      # Restoring what the registry already holds changes nothing, so it moves
      # no generation and drops no cache. The spec harness restores around
      # every example, and a generation bump each time threw away every
      # generation-keyed answer -- kinds, work definitions, routes, health,
      # conformance -- after examples that had left the registry alone.
      def restore(snapshot)
        restored = @mutex.synchronize do
          next false if holds?(snapshot)

          @generation += 1
          @plugins = snapshot.plugins.dup
          @direct_providers = Hash.new { |h, k| h[k] = [] }
          @plugin_name_cache.clear
          snapshot.direct_providers.each { |ep, providers| @direct_providers[ep] = providers.dup }
          true
        end
        clear_plugin_record_cache! if restored
      end

      # The same manifests in the same order, and the same direct providers.
      # Reading a point's direct providers adds an empty entry for it, so an
      # absent point and an empty one count as equal. Called inside @mutex.
      def holds?(snapshot)
        return false unless @plugins.size == snapshot.plugins.size
        return false unless @plugins.each_with_index.all? { |manifest, index| manifest.equal?(snapshot.plugins[index]) }

        (@direct_providers.keys | snapshot.direct_providers.keys).all? do |extension_point|
          @direct_providers.fetch(extension_point, []) == snapshot.direct_providers.fetch(extension_point, [])
        end
      end
      private :holds?

      # PluginRecord marks a thread that saved a record in a transaction it has
      # not committed, and clears the mark when it commits or rolls back.
      def note_uncommitted_plugin_record_write! = (Thread.current[:syrus_uncommitted_plugin_record_write] = true)

      def clear_uncommitted_plugin_record_write! = Thread.current[:syrus_uncommitted_plugin_record_write] = nil

      def uncommitted_plugin_record_write? = Thread.current[:syrus_uncommitted_plugin_record_write] == true

      # How many times this process has read plugin_records into the shared
      # snapshot. The spec harness compares it across an example: a snapshot
      # read before the example began came from committed rows, while one read
      # during it may hold writes that the example's rollback then undid.
      def plugin_record_cache_builds = @plugin_record_cache_mutex.synchronize { @plugin_record_cache_builds }

      def clear_plugin_record_cache!
        @mutex.synchronize { @generation += 1 }
        @plugin_record_cache_mutex.synchronize do
          @plugin_record_cache_by_name = nil
          @plugin_record_cache_expires_at = nil
        end
      end

      # Access-sensitive reads must see cross-process changes immediately.
      # Expire once without clearing the previous signature or advancing the
      # generation when the registrations haven't changed.
      def expire_plugin_records!
        @plugin_record_cache_mutex.synchronize { @plugin_record_cache_expires_at = 0 }
      end

      def with_plugin_record_cache_ttl(ttl)
        previous_ttl = Thread.current[:syrus_plugin_record_cache_ttl]
        Thread.current[:syrus_plugin_record_cache_ttl] = ttl
        clear_plugin_record_cache!
        yield
      ensure
        Thread.current[:syrus_plugin_record_cache_ttl] = previous_ttl
        clear_plugin_record_cache!
      end

      # A failed on_boot must not leave orphaned effects waiting for a
      # disable/shutdown that may never come, so a raise drains whatever
      # got registered before the failure (same policy as PluginLifecycleJob
      # applies to on_enable).
      def fire_boot_callbacks!
        Syrus::Plugin::Lifecycle.callback_providers.each do |provider|
          provider.on_boot
        rescue StandardError => e
          drain_effects_for_callback_provider(provider)
          Rails.logger.warn("[PluginRegistry] on_boot failed for #{provider}: #{e.class}: #{e.message}")
        end
      end

      # Always drains, success or failure, so a plugin's on_boot/on_enable
      # effects are guaranteed to run in reverse registration order on
      # process shutdown even though it doesn't route through
      # PluginLifecycleJob like the operator-triggered on_disable does.
      def fire_shutdown_callbacks!
        Syrus::Plugin::Lifecycle.callback_providers.each do |provider|
          provider.on_shutdown
        rescue StandardError => e
          Rails.logger.warn("[PluginRegistry] on_shutdown failed for #{provider}: #{e.class}: #{e.message}")
        ensure
          drain_effects_for_callback_provider(provider)
        end
      end

      # Memoized for the life of the request (or example), because this is
      # consulted once per manifest rather than once per caller.
      # `plugin_enabled?` and `upsert_plugin_record!` both call it inside loops
      # over every bundled plugin, so a single registry consultation issued one
      # AppSetting query per plugin.
      #
      # Measured in the test suite: 66,085 of 72,089 total queries were
      # "AppSetting Load", 65,484 of them from this method -- 218 per example,
      # on examples that touch no plugin and assert nothing about settings. It
      # is the same shape in production, where plugin_registry.all_plugins logs
      # as a 1.1-1.4s phase carrying "AppSetting Load, count: 27".
      #
      # Current is reset per request and per example, so the cache has the same
      # lifetime as the existing feature_enabled_cache beside it, and
      # AppSetting invalidates it on save when the flag actually changes.
      #
      # The cache is consulted first: plugin_enabled? asks once per
      # experimental manifest, so the table and column checks below -- each a
      # schema-cache lookup -- ran on every one of those calls although only a
      # miss needs them. A miss reads the one column, not the settings row
      # (AppSetting.stored_beta_mode_enabled).
      def beta_mode_enabled?
        cached = cached_beta_mode_enabled
        return cached unless cached.nil?

        return true unless defined?(AppSetting) && AppSetting.respond_to?(:current)
        return true if ENV["SECRET_KEY_BASE_DUMMY"].present?
        return true unless model_table_available?(AppSetting) && AppSetting.column_names.include?("beta_mode_enabled")

        value = AppSetting.stored_beta_mode_enabled == true
        store_cached_beta_mode_enabled(value)
        value
      rescue ActiveRecord::ActiveRecordError => e
        # Beta mode decides whether experimental plugins may be enabled, so an
        # unreadable flag must not read as "on".
        raise EnablementUnavailable, "beta mode could not be read: #{e.class}: #{e.message}"
      end

      # Called by AppSetting when beta_mode_enabled changes. Separate from
      # clear_plugin_record_cache! because this one has to fire inside a
      # transaction too: transactional tests never commit, so an after_commit
      # hook would leave a toggled flag invisible for the rest of the example.
      def clear_beta_mode_cache!
        return unless current_attributes_available?

        Current.beta_mode_enabled_cache = nil
      end

      private

      def current_attributes_available?
        defined?(Current) && Current.respond_to?(:beta_mode_enabled_cache)
      end

      def cached_beta_mode_enabled
        return nil unless current_attributes_available?

        Current.beta_mode_enabled_cache
      end

      def store_cached_beta_mode_enabled(value)
        return unless current_attributes_available?

        Current.beta_mode_enabled_cache = value
      end

      def drain_effects_for_callback_provider(provider)
        plugin_name = plugin_name_for(provider)
        Syrus::Plugin::EffectRegistry.drain!(plugin_name) if plugin_name
      end

      # Lower prepare_priority runs/orders first; a stable index tiebreak
      # keeps registration order for plugins that don't set one (default 100
      # for all), so this is a no-op ordering change for every other
      # extension point.
      def sort_by_prepare_priority(plugins)
        plugins.sort_by.with_index { |m, i| [ m.prepare_priority, i ] }
      end

      # The manifest fields mirrored onto a plugin's record. Registration and a
      # lookup that finds the record missing both write them, so both build
      # them here: when they differed, a plugin re-registered at boot rewrote
      # its record -- and every user's dashboard chrome revision -- whenever
      # the lookup had written it since.
      def record_manifest_metadata(manifest)
        {
          version: manifest.version,
          display_name: manifest.display_name,
          display_name_i18n_key: manifest.display_name_i18n_key,
          description: manifest.description,
          description_i18n_key: manifest.description_i18n_key,
          long_description: manifest.long_description,
          long_description_i18n_key: manifest.long_description_i18n_key,
          homepage: manifest.homepage,
          icon_url: manifest.icon_url,
          category: manifest.category,
          author: manifest.metadata.to_h[:author],
          extension_points: manifest.provides.keys.map(&:to_s).sort
        }.compact
      end

      def upsert_plugin_record!(name:, default_enabled:, disableable:, experimental:, metadata:)
        record = PluginRecord.find_or_initialize_by(name: name)
        record.enabled = default_enabled && (!experimental || beta_mode_enabled?) if record.new_record?
        record.default_enabled = default_enabled if record.has_attribute?(:default_enabled)
        record.disableable = disableable if record.has_attribute?(:disableable)
        record.experimental = experimental if record.has_attribute?(:experimental)
        record.config = record.config.to_h.merge("manifest" => metadata)
        record.enabled = true if !disableable && !record.enabled?
        record.display_name = metadata[:display_name] if record.has_attribute?(:display_name)
        record.description = metadata[:description] if record.has_attribute?(:description)
        record.category = metadata[:category] if record.has_attribute?(:category)
        record.author = metadata[:author] if record.has_attribute?(:author)
        record.extension_points = extension_points_token_list(metadata[:extension_points]) if record.has_attribute?(:extension_points)
        # Every process boot re-registers every plugin; skip the write when
        # the manifest mirror is already current (and PluginRecord's
        # remember_enablement stamp has nothing to record).
        unstamped = record.enabled? && record.has_attribute?(:ever_enabled) && !record.ever_enabled?
        record.save! if record.new_record? || record.changed? || unstamped
      end

      def validate_experimental_default!(name, experimental, default_enabled)
        return unless experimental && default_enabled

        raise RegistrationError, "Experimental plugin #{name.inspect} must be default-disabled"
      end

      def validate_release_posture!(default_enabled:, disableable:, experimental:)
        { default_enabled:, disableable:, experimental: }.each do |name, value|
          next if value.equal?(true) || value.equal?(false)

          raise RegistrationError, "#{name} must be true or false"
        end
      end

      def extension_points_token_list(points)
        tokens = Array(points).map(&:to_s).reject(&:blank?).sort
        tokens.any? ? "\n#{tokens.join("\n")}\n" : nil
      end

      # PluginRecord rows by name, read for an enablement decision:
      #
      # - nil for an asset build (SECRET_KEY_BASE_DUMMY): there is no instance
      #   and no database, and the build needs every plugin's assets;
      # - {} when the database or the plugin_records table does not exist yet
      #   (db:create, a fresh database before migration): the declared
      #   defaults decide, exactly as the records about to be created will;
      # - otherwise the rows. Any other database error is retried a few times
      #   and then raised as EnablementUnavailable, never answered by treating
      #   installed plugins as enabled.
      def enablement_records(plugins)
        return nil if build_time_without_database?

        attempt = 0
        begin
          records_for(plugins)
        rescue ActiveRecord::NoDatabaseError
          # `db:create` and a first `db:prepare` boot before the database
          # exists: no records exist either, so the defaults are the answer.
          {}
        rescue ActiveRecord::ActiveRecordError => e
          return {} if plugin_records_table_missing?

          attempt += 1
          if attempt >= ENABLEMENT_READ_ATTEMPTS
            raise EnablementUnavailable, "plugin enablement could not be read after #{attempt} attempts: #{e.class}: #{e.message}"
          end

          enablement_retry_sleep(ENABLEMENT_RETRY_DELAYS.fetch(attempt - 1, ENABLEMENT_RETRY_DELAYS.last))
          retry
        end
      end

      def build_time_without_database? = ENV["SECRET_KEY_BASE_DUMMY"].present?

      def plugin_records_table_missing?
        !model_table_available?(PluginRecord)
      rescue ActiveRecord::ActiveRecordError
        false
      end

      # A process can boot while another setup process is preparing the
      # database. Active Record caches that initial negative table lookup, so
      # retry it without the one-table cache entry before deciding that the
      # table is genuinely absent.
      def model_table_available?(model)
        return true if model.table_exists?

        model.connection.schema_cache.clear_data_source_cache!(model.table_name)
        model.table_exists?
      end

      def enablement_retry_sleep(seconds) = sleep(seconds)

      def plugin_enabled?(manifest, record)
        return false if manifest.experimental? && !beta_mode_enabled?
        return manifest.default_enabled? unless record
        return true unless manifest.disableable?

        record.effective_enabled?
      end

      def records_for(plugins)
        records = plugin_records_by_name.slice(*plugins.map(&:name))
        missing = plugins.reject { |manifest| records.key?(manifest.name) }
        missing.each do |manifest|
          upsert_plugin_record!(
            name: manifest.name,
            default_enabled: manifest.default_enabled,
            disableable: manifest.disableable,
            experimental: manifest.experimental,
            metadata: record_manifest_metadata(manifest)
          )
        end
        records = plugin_records_by_name.slice(*plugins.map(&:name)) if missing.any?
        records
      end

      def plugin_records_by_name
        # The snapshot is cleared when a write commits. Until then, the thread
        # that wrote reads the table itself -- enabling a plugin and then
        # validating against it in one transaction must see the enable --
        # and keeps its uncommitted view out of the snapshot every other
        # thread shares.
        return PluginRecord.all.index_by(&:name) if uncommitted_plugin_record_write?

        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        @plugin_record_cache_mutex.synchronize do
          if @plugin_record_cache_by_name && @plugin_record_cache_expires_at.to_f > now
            return @plugin_record_cache_by_name
          end

          previous = @plugin_record_cache_by_name
          @plugin_record_cache_by_name = PluginRecord.all.index_by(&:name)
          @plugin_record_cache_expires_at = now + plugin_record_cache_ttl.to_f
          @plugin_record_cache_builds += 1

          # A disable performed in another process reaches this one only here,
          # when the TTL expires and we re-read the table. Bumping the
          # generation on an actual change is what lets everything downstream
          # key on a plain integer instead of re-deriving enabled state on
          # every read -- see Syrus::Installer.
          bump_generation! if previous && enabled_signature(previous) != enabled_signature(@plugin_record_cache_by_name)

          @plugin_record_cache_by_name
        end
      end

      def plugin_record_cache_ttl
        Thread.current[:syrus_plugin_record_cache_ttl] || PLUGIN_RECORD_CACHE_TTL
      end

      def enabled_signature(records)
        records.map { |name, record| [ name, record.effective_enabled? ] }.sort
      end

      def manifest_with_record(manifest, record)
        manifest.with(
          enabled: plugin_enabled?(manifest, record),
          default_enabled: record.has_attribute?(:default_enabled) ? record.default_enabled : manifest.default_enabled,
          disableable: record.has_attribute?(:disableable) ? record.disableable : manifest.disableable,
          experimental: record.has_attribute?(:experimental) ? record.experimental : manifest.experimental
        )
      end

      def performance_phase(name, metadata = {}, &block)
        if defined?(PerformanceLogging)
          PerformanceLogging.phase(name, metadata, &block)
        else
          yield
        end
      end

      # "Syrus" is not a real author - it's the product itself. Plugins must
      # credit an actual person or organization (blank/absent is still
      # allowed for lightweight test registrations).
      def validate_author!(author)
        return if author.blank?

        if author.to_s.strip.casecmp("syrus").zero?
          raise RegistrationError, "\"Syrus\" is not a valid plugin author"
        end
      end

      # Blank/absent category is still allowed (lightweight test registrations
      # and register_direct providers don't carry one), but a present value
      # must resolve to a known Syrus::Plugin::Category key.
      def validate_category!(category)
        return if category.blank?

        unless Syrus::Plugin::Category.valid?(category)
          raise RegistrationError,
            "Unknown plugin category #{category.inspect}. Valid: #{Syrus::Plugin::Category.values.inspect}"
        end
      end

      def normalize_events!(events)
        Hash(events).each_with_object({}) do |(name, delivery), normalized|
          event_name = name.to_s
          mode = delivery.to_sym

          if event_name.blank?
            raise RegistrationError, "Plugin event names cannot be blank"
          end

          unless %i[async inline].include?(mode)
            raise RegistrationError,
              "Unknown delivery mode #{delivery.inspect} for event #{event_name.inspect}. Valid: [:async, :inline]"
          end

          normalized[event_name] = mode
        end
      end

      def validate_core_event_name_uniqueness!(events)
        collisions = events.keys & Syrus::Events::EVENTS.keys
        return if collisions.empty?

        raise RegistrationError,
          "Plugin event names cannot override core events: #{collisions.inspect}"
      end

      def validate_plugin_event_name_uniqueness!(events, plugin_name:)
        existing = @plugins.each_with_object({}) do |manifest, names|
          manifest.events.each_key { |event_name| names[event_name] = manifest.name }
        end
        collisions = events.keys & existing.keys
        return if collisions.empty?

        details = collisions.map do |event_name|
          "#{event_name.inspect} already declared by #{existing[event_name].inspect}"
        end
        raise RegistrationError,
          "Plugin #{plugin_name.inspect} declares duplicate event name(s): #{details.join(', ')}"
      end

      def normalize_links!(links)
        Array(links).map do |link|
          attrs = link.to_h.stringify_keys
          if attrs["label"].blank? || attrs["href"].blank?
            raise RegistrationError, "Plugin links require label and href"
          end

          {
            "label" => attrs.fetch("label").to_s,
            "href" => attrs.fetch("href").to_s,
            "description" => attrs["description"].presence,
            "kind" => attrs.fetch("kind", "surface").to_s,
            "enabled_only" => attrs.fetch("enabled_only", true) != false
          }.compact
        end
      end

      DEFAULT_CREDENTIAL_TYPE_NAMES = %w[
        env
        file_blob
        json
        ssh_private_key
        token
      ].freeze
      RESERVED_CREDENTIAL_CONSUMER_NAMES = %w[credential.exec credential.ssh-agent].freeze
      CREDENTIAL_TYPE_NAME_PATTERN = /\A[a-z0-9_]+(?:\.[a-z0-9_]+)*\z/

      def normalize_credential_types!(plugin_name:, credential_types:, credential_type_names:)
        entries = Array(credential_type_names).flatten.map { |name| { name: name } } + credential_type_entry_list(credential_types)

        entries.map do |entry|
          attrs =
            if entry.respond_to?(:to_h)
              entry.to_h.stringify_keys
            else
              { "name" => entry }
            end
          name = attrs.fetch("name", nil).to_s

          if name.blank?
            raise RegistrationError, "Credential type names cannot be blank"
          end

          unless name.match?(CREDENTIAL_TYPE_NAME_PATTERN)
            raise RegistrationError,
              "Credential type name #{name.inspect} must use lowercase alphanumeric/underscore segments, such as #{plugin_name}.example"
          end

          unless credential_type_owned_by_plugin?(plugin_name, name)
            raise RegistrationError,
              "Credential type name #{name.inspect} must be namespaced with the declaring plugin name #{plugin_name.inspect}"
          end

          normalized = {
            "name" => name,
            "label" => attrs["label"].presence,
            "description" => attrs["description"].presence
          }.compact
          normalized["typed_consumer"] = normalize_typed_credential_consumer!(attrs["typed_consumer"]) if attrs["typed_consumer"].present?
          normalized
        end.tap do |normalized|
          duplicates = normalized.map { |entry| entry.fetch("name") }.tally.select { |_name, count| count > 1 }.keys
          if duplicates.any?
            raise RegistrationError,
              "Plugin #{plugin_name.inspect} declares duplicate credential type name(s): #{duplicates.inspect}"
          end
          consumer_duplicates = normalized.filter_map { |entry| entry.dig("typed_consumer", "name") }.tally.select { |_name, count| count > 1 }.keys
          if consumer_duplicates.any?
            raise RegistrationError,
              "Plugin #{plugin_name.inspect} declares duplicate typed credential consumer name(s): #{consumer_duplicates.inspect}"
          end
        end
      end

      def normalize_typed_credential_consumer!(declaration)
        attrs = declaration.respond_to?(:to_h) ? declaration.to_h.stringify_keys : {}
        name = attrs["name"].to_s
        description = attrs["description"].to_s
        unless name.match?(/\A[a-z][a-z0-9_.:-]*\z/)
          raise RegistrationError, "Typed credential consumer name #{name.inspect} is invalid"
        end
        raise RegistrationError, "Typed credential consumer #{name.inspect} requires a description" if description.blank?

        { "name" => name, "description" => description }
      end

      def credential_type_entry_list(entries)
        if entries.respond_to?(:key?) && (entries.key?(:name) || entries.key?("name"))
          [ entries ]
        else
          Array(entries)
        end
      end

      def credential_type_owned_by_plugin?(plugin_name, name)
        name.start_with?("#{plugin_name}.") ||
          (plugin_name == "credential_store" && DEFAULT_CREDENTIAL_TYPE_NAMES.include?(name))
      end

      def validate_credential_type_name_uniqueness!(credential_types, plugin_name:)
        existing = @plugins.each_with_object({}) do |manifest, names|
          manifest.credential_types.each { |entry| names[entry.fetch("name")] = manifest.name }
        end
        collisions = credential_types.map { |entry| entry.fetch("name") } & existing.keys
        existing_consumers = @plugins.each_with_object({}) do |manifest, names|
          manifest.credential_types.each do |entry|
            consumer_name = entry.dig("typed_consumer", "name")
            names[consumer_name] = manifest.name if consumer_name
          end
        end
        consumer_collisions = credential_types.filter_map { |entry| entry.dig("typed_consumer", "name") } & existing_consumers.keys
        reserved_consumer_collisions = credential_types.filter_map { |entry| entry.dig("typed_consumer", "name") } & RESERVED_CREDENTIAL_CONSUMER_NAMES
        return if collisions.empty? && consumer_collisions.empty? && reserved_consumer_collisions.empty?

        details = collisions.map do |credential_type_name|
          "#{credential_type_name.inspect} already declared by #{existing[credential_type_name].inspect}"
        end
        details.concat(consumer_collisions.map do |consumer_name|
          "typed consumer #{consumer_name.inspect} already declared by #{existing_consumers[consumer_name].inspect}"
        end)
        details.concat(reserved_consumer_collisions.map do |consumer_name|
          "typed consumer #{consumer_name.inspect} is reserved by credential_store"
        end)
        raise RegistrationError,
          "Plugin #{plugin_name.inspect} declares duplicate credential type name(s): #{details.join(', ')}"
      end

      def validate_provides!(provides)
        provides.each do |key, klass|
          # A qualified name belongs to whichever plugin hosts it. Its shape is
          # that host's business, not core's, so there is no interface to check
          # here -- and it is deliberately not an error to name a host that is
          # not installed: the contribution is simply inert, the same way an
          # optional dependency is.
          next if key.to_s.include?(":")

          unless EXTENSION_POINTS.include?(key)
            raise RegistrationError,
              "Unknown extension point #{key.inspect}. Valid: #{EXTENSION_POINTS.inspect}"
          end

          interface = INTERFACE_FOR[key].call
          Array(klass).each do |k|
            unless k.include?(interface)
              raise RegistrationError,
                "#{k} must include #{interface} to register as #{key}"
            end
          end
        end
      end

      # Called inside the mutex so it sees the current @plugins snapshot.
      # Only checks tool sets that already implement .tool_definitions - stubs
      # that include the interface module without implementing the full API
      # (common in unit tests) are skipped.
      def validate_mcp_tool_name_uniqueness!(provides)
        new_tool_sets = (Array(provides[:mcp_tool_set]) + Array(provides[:chat_mcp_tool_set]))
          .select { |ts| ts.respond_to?(:tool_definitions) }
        return if new_tool_sets.empty?

        existing_plugin_names = @plugins
          .flat_map { |m| Array(m.provides[:mcp_tool_set]) + Array(m.provides[:chat_mcp_tool_set]) }
          .select { |ts| ts.respond_to?(:tool_definitions) }
          .flat_map { |ts| safe_tool_definitions(ts).map { |d| d[:name] } }
        existing_names = core_mcp_tool_names + existing_plugin_names

        new_tool_sets.each do |ts|
          safe_tool_definitions(ts).each do |defn|
            if existing_names.include?(defn[:name])
              raise RegistrationError,
                "MCP tool name collision: #{defn[:name].inspect} is already registered by another tool set"
            end
          end
        end
      end

      # Called inside the mutex so it sees the current @plugins snapshot.
      # A duplicate id would otherwise produce two frontend tabs sharing the
      # same `plugin:<id>` React key/tab identifier, making the second one
      # unreachable.
      def validate_workspace_tab_id_uniqueness!(provides)
        new_tab_sets = Array(provides[:workspace_tab]).select { |ts| ts.respond_to?(:workspace_tabs) }
        return if new_tab_sets.empty?

        existing_ids = @plugins
          .flat_map { |m| Array(m.provides[:workspace_tab]) }
          .select { |ts| ts.respond_to?(:workspace_tabs) }
          .flat_map { |ts| safe_workspace_tab_ids(ts) }

        new_tab_sets.each do |ts|
          safe_workspace_tab_ids(ts).each do |id|
            if existing_ids.include?(id)
              raise RegistrationError,
                "Workspace tab id collision: #{id.inspect} is already registered by another plugin"
            end
          end
        end
      end

      def safe_workspace_tab_ids(tab_set)
        Array(tab_set.workspace_tabs).map { |tab| tab.to_h.symbolize_keys.fetch(:id).to_s }
      rescue StandardError, NotImplementedError
        []
      end

      def safe_tool_definitions(tool_set)
        method = tool_set.method(:tool_definitions)
        keywords = method.parameters.select { |type, _name| type == :key || type == :keyreq }.map(&:last)
        if keywords.include?(:context)
          tool_set.tool_definitions(context: nil)
        elsif keywords.include?(:tier)
          tool_set.tool_definitions(tier: nil)
        elsif method.arity.zero?
          tool_set.tool_definitions
        else
          tool_set.tool_definitions
        end
      end

      def core_mcp_tool_names
        return [] unless defined?(SyrusMcp::CoreToolSet)

        safe_tool_definitions(SyrusMcp::CoreToolSet).map { |d| d[:name] }
      rescue NameError
        []
      end
    end
  end
end
