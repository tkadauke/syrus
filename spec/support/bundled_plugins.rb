module Syrus
  module SpecSupport
    module BundledPlugins
      # Plugin specs exercise installed plugin behavior, independently of the
      # fresh-install policy encoded by default_enabled. Keep capabilities
      # whose suites rely on cross-plugin registration enabled in the shared
      # test instance; default-policy examples recreate their records under
      # :reset_plugin_registry instead.
      TEST_ENABLED_PLUGIN_NAMES = %w[
        claude_agent codex_agent agy_agent
        build_cache credential_store design_docs django java kotlin
        monitors sdlc_pipeline spending_insights team_directory
      ].freeze
      EXAMPLE_ENABLED_PLUGIN_PATHS = {
        "coworkers" => %r{
          \A\./(?:
            spec/(?:
              architecture/review_artifact_writes_spec\.rb |
              services/(?:syrus_mcp/submit_adversarial_review_tool|syrus_yml|app/job_detail_payload_artifacts|workflows/review_gate_registry|mcp/tools/provider_routing_tools|provider_routing/resolver|steps/review_panel)_spec\.rb
            )\z |
            spec/models/provider_routing_rule_spec\.rb\z |
            spec/requests/api/v1/app/provider_routing_rules_spec\.rb\z |
            plugins/coworkers/spec/
          )
        }x,
        "git_history" => %r{\A\./plugins/git_history/spec/},
        "operator_briefing" => %r{\A\./plugins/operator_briefing/spec/}
      }.freeze
      TEST_DISABLED_PLUGIN_NAMES = EXAMPLE_ENABLED_PLUGIN_PATHS.keys.freeze
      BETA_MODE_EXCLUDED_SPEC_PATHS = %r{
        \A\./spec/
        (?:
          lib/syrus/(?:installer|plugin_registry)_spec|
          models/feature_spec|
          requests/api/v1/(?:app/)?admin/(?:features|plugins)_spec
        )\.rb\z
      }x

      module_function

      # The names this hook has to see enabled, derived from the boot snapshot
      # and therefore constant for the life of the process. Computing it costs
      # one all_plugins call; caching it is what lets the per-example check
      # below avoid paying that call again.
      def required_enabled_plugin_names
        return @required_enabled_plugin_names if @required_enabled_plugin_names

        manifests = Syrus::PluginRegistry.all_plugins
        # An empty registry means this ran while an example had reset it, not
        # that the instance has no plugins: the around hook calls this before
        # it restores the boot snapshot. Don't memoize that -- return nil and
        # let the caller fall through to the full restore loop.
        return nil if manifests.empty?

        @required_enabled_plugin_names =
          (manifests.select(&:default_enabled?).map(&:name) + TEST_ENABLED_PLUGIN_NAMES).uniq.to_set
      rescue ActiveRecord::ActiveRecordError
        nil
      end

      # True when every required plugin is already enabled, in one query.
      def required_records_already_enabled?
        required = required_enabled_plugin_names
        return false if required.nil?

        enabled_names = PluginRecord.where(enabled: true).pluck(:name).to_set
        required.subset?(enabled_names) && TEST_DISABLED_PLUGIN_NAMES.none? { |name| enabled_names.include?(name) }
      rescue ActiveRecord::ActiveRecordError
        false
      end

      def restore_test_provider_records
        # Fast path, and the reason this method is not simply the loop below.
        #
        # The loop is idempotent: it enables about thirty plugins that the
        # before(:suite) hook has already enabled, and transactional fixtures
        # roll back anything an example did to those rows. So on the
        # overwhelming majority of examples it rediscovers a state that was
        # already true -- at the cost of an all_plugins call plus a
        # find_or_create_by per plugin, with the cache cleared at the end so
        # the next example's all_plugins is cold again.
        #
        # Measured: 200 trivial examples took 10.53s with this hook and 0.205s
        # without it -- 51ms of the 52.6ms per-example harness overhead, or
        # about 35% of the whole suite's wall clock, spent restoring a registry
        # that the example never touches. The same all_plugins call is logged at
        # 1.1-1.4s in production.
        #
        # Verifying the state costs one query. Do that, and only fall through to
        # the restore when something actually has to change.
        if required_records_already_enabled?
          forget_plugin_records_read_since_trusted
          return true
        end

        # Rails can load this support file before test database maintenance has
        # replaced the schema. Enable the providers only after that maintenance
        # finishes; doing it in an initializer creates rows that db:prepare can
        # immediately erase, leaving every registry-backed validation disabled.
        # all_plugins materializes missing PluginRecord rows from the boot snapshot.
        manifests = Syrus::PluginRegistry.all_plugins

        manifests.each do |manifest|
          next unless manifest.default_enabled?

          record = PluginRecord.find_or_create_by!(name: manifest.name)
          record.update!(enabled: true) unless record.enabled?
        end

        TEST_ENABLED_PLUGIN_NAMES.each do |plugin_name|
          record = PluginRecord.find_or_create_by!(name: plugin_name)
          record.update!(enabled: true) unless record.enabled?
        end
        TEST_DISABLED_PLUGIN_NAMES.each do |plugin_name|
          record = PluginRecord.find_or_create_by!(name: plugin_name)
          record.update!(enabled: false) if record.enabled?
        end
        Syrus::PluginRegistry.clear_plugin_record_cache!
        false
      rescue ActiveRecord::ActiveRecordError
        # The registry itself fails open when plugin_records is unreadable.
        # Match that behavior here so database maintenance failures surface in
        # the example that needs the database, not in this global support hook.
        false
      end

      # The registry's plugin-record snapshot is process memory that outlives
      # an example. One read from committed rows -- before the example began --
      # is still right afterwards. One read during the example may hold rows
      # it wrote and then rolled back, and the rollback runs no commit
      # callback to drop it. So the snapshot is kept unless it was read again
      # after trust_plugin_record_snapshot! last vouched for it.
      #
      # Clearing it unconditionally cost every example a cold read of
      # plugin_records and, through the generation bump, every answer keyed on
      # the registry generation (kinds, work definitions, routes, health).
      def forget_plugin_records_read_since_trusted
        builds = Syrus::PluginRegistry.plugin_record_cache_builds
        return if @trusted_plugin_record_cache_builds == builds

        Syrus::PluginRegistry.clear_plugin_record_cache!
        # Nothing is cached now, so nothing unvouched-for is either.
        @trusted_plugin_record_cache_builds = builds
      end

      # Called with the database at the committed state the next example starts
      # from: whatever snapshot the registry holds now was read from it.
      def trust_plugin_record_snapshot!
        @trusted_plugin_record_cache_builds = Syrus::PluginRegistry.plugin_record_cache_builds
      end

      # An example without a transaction commits what it writes, including
      # writes that bypass PluginRecord's callbacks (update_all), so nothing
      # read during it is vouched for.
      def distrust_plugin_record_snapshot!
        @trusted_plugin_record_cache_builds = nil
      end

      def transactional?(example)
        group = example.example_group
        group.respond_to?(:use_transactional_tests) && group.use_transactional_tests
      end

      # Returns the plugins this example's path switches on.
      def restore_example_plugin_records(example)
        plugin_names = EXAMPLE_ENABLED_PLUGIN_PATHS.filter_map do |plugin_name, path_pattern|
          plugin_name if path_pattern.match?(example.metadata[:file_path].to_s)
        end
        return plugin_names if plugin_names.empty?

        plugin_names.each do |plugin_name|
          record = PluginRecord.find_or_create_by!(name: plugin_name)
          record.update!(enabled: true) unless record.enabled?
        end
        Syrus::PluginRegistry.clear_plugin_record_cache!
        plugin_names
      rescue ActiveRecord::ActiveRecordError
        # Match restore_test_provider_records: database maintenance failures
        # should surface in the example that actually needs the database.
        plugin_names
      end

      # Installed effects -- chat message observers, chat session methods,
      # rehydrators -- live on process-global classes and only follow plugin
      # state when Syrus::Installer.sync! runs. Restoring the registry moves
      # the generation but syncs nothing, so without this an example ran with
      # whatever an earlier example last synced. A request path that never
      # happens to sync before it commits (posting a chat message) then saw
      # the coworkers plugin enabled but not installed, and silently dropped
      # its mention-delivery callback.
      #
      # A full sync re-applies every install (~7ms), too much to pay on every
      # example. Skip it only when nothing has been re-applied or disposed
      # since this hook last synced and the example expects the same plugin
      # state that sync installed: then what is installed is already right.
      def sync_installed_effects(baseline:, example_plugin_names:)
        key = [ example_plugin_names.sort, Syrus::PluginRegistry.beta_mode_enabled? ]
        if baseline && @installed_effects_key == key && @installed_effects_revision == Syrus::Installer.applied_revision
          return false
        end

        Syrus::Installer.sync!
        @installed_effects_key = baseline ? key : nil
        @installed_effects_revision = Syrus::Installer.applied_revision
        true
      end

      def beta_mode_excluded?(example)
        example.metadata[:reset_plugin_registry] ||
          BETA_MODE_EXCLUDED_SPEC_PATHS.match?(example.metadata[:file_path].to_s)
      end

      def with_default_beta_mode(example)
        begin
          return yield unless defined?(AppSetting) && AppSetting.respond_to?(:current)
          return yield unless app_settings_table_available? && AppSetting.column_names.include?("beta_mode_enabled")

          # The before(:suite) call establishes true as the common baseline.
          # Transactional examples roll their own changes back to that value,
          # so ordinary core and plugin specs should not pay for two writes to
          # the singleton settings row. Only default-policy specs toggle it.
          # The plugin registry's memoized beta-mode value does not see a
          # rollback, so it is dropped before the read that refills it.
          Syrus::PluginRegistry.clear_beta_mode_cache!
          previous = stored_beta_mode
          desired = !beta_mode_excluded?(example)
          AppSetting.current.update!(beta_mode_enabled: desired) unless previous == desired
        rescue ActiveRecord::ActiveRecordError, Syrus::PluginRegistry::EnablementUnavailable => e
          report_beta_mode_failure("could not set beta mode for #{example.metadata[:file_path]}", e)
          return yield
        end

        yield
      ensure
        unless previous.nil?
          begin
            Syrus::PluginRegistry.clear_beta_mode_cache!
            AppSetting.current.update!(beta_mode_enabled: previous) if stored_beta_mode != previous
          rescue ActiveRecord::ActiveRecordError, Syrus::PluginRegistry::EnablementUnavailable
            nil
          end
        end
      end

      # The flag alone: loading the whole singleton row three times around
      # every example was a third of what an empty example cost. Read through
      # the registry's per-request memo, so installing effects for the example
      # asks no second time; AppSetting drops the memo when the flag is saved,
      # and the example's Current.reset drops it before the ensure reads again.
      def stored_beta_mode = Syrus::PluginRegistry.beta_mode_enabled?

      def establish_default_beta_mode
        return unless defined?(AppSetting) && AppSetting.respond_to?(:current)
        return unless app_settings_table_available? && AppSetting.column_names.include?("beta_mode_enabled")

        settings = AppSetting.current.reload
        Syrus::PluginRegistry.clear_beta_mode_cache!
        settings.update!(beta_mode_enabled: true) unless settings.beta_mode_enabled?
      rescue ActiveRecord::ActiveRecordError => e
        report_beta_mode_failure("could not establish the beta-mode baseline", e)
        nil
      end

      def app_settings_table_available?
        return true if AppSetting.table_exists?

        AppSetting.connection.schema_cache.clear_data_source_cache!(AppSetting.table_name)
        AppSetting.table_exists?
      end

      # Both callers carry on without the beta-mode default, so the examples
      # that depend on it fail far from the cause. Say why, once per error,
      # where the failing run's output will show it.
      def report_beta_mode_failure(context, error)
        @reported_beta_mode_failures ||= Set.new
        signature = "#{error.class}: #{error.message}"
        return unless @reported_beta_mode_failures.add?(signature)

        warn "[bundled_plugins] #{context}: #{signature}"
      end
    end
  end
end

# Restore the bundled plugin registry around each example so registry-backed
# model validations, settings payloads, and provider lookups behave the way
# they do at runtime.
#
# config/initializers/plugin_registry.rb snapshots the registry in test mode
# once boot has finished and every bundled plugin engine has self-registered.
# Restoring that snapshot here means the harness carries no hand-maintained
# list of plugins: adding a bundled plugin makes it visible to specs with no
# change to this file, and an inlined manifest can never drift from the real
# one.
#
# Examples tagged :reset_plugin_registry opt out of the leading restore so
# their own around/before block gets a genuinely empty registry. The ensure
# restore still prevents those examples from leaking an empty registry into
# teardown or process-level hooks.
RSpec.configure do |config|
  restore_test_provider_records = proc do
    Syrus::SpecSupport::BundledPlugins.restore_test_provider_records
  end

  config.before(:suite) do
    Struct.new(:metadata).new({ file_path: "./spec/support/bundled_plugins.rb" }).then do |example|
      Syrus::SpecSupport::BundledPlugins.with_default_beta_mode(example, &restore_test_provider_records)
    end
    Syrus::SpecSupport::BundledPlugins.establish_default_beta_mode
  end

  config.around do |example|
    snapshot = Syrus::PluginRegistry.boot_snapshot
    family_snapshot = Syrus::Plugin::Family.snapshot
    Syrus::SpecSupport::BundledPlugins.forget_plugin_records_read_since_trusted
    # Plugin circuit breakers live in process memory. An example that makes a
    # plugin raise enough times opens its circuit for the cooldown, and every
    # later example in the process then silently loses that plugin's
    # providers -- order-dependent failures far from the cause.
    Syrus::PluginInvocation.runtime_health.reset! if defined?(Syrus::PluginInvocation)
    Syrus::SpecSupport::BundledPlugins.with_default_beta_mode(example) do
      unless example.metadata[:reset_plugin_registry]
        baseline = restore_test_provider_records.call
        example_plugin_names = Syrus::SpecSupport::BundledPlugins.restore_example_plugin_records(example)
        Syrus::PluginRegistry.restore(snapshot) if snapshot
        Syrus::SpecSupport::BundledPlugins.sync_installed_effects(baseline:, example_plugin_names:)
      end
      Syrus::SpecSupport::BundledPlugins.trust_plugin_record_snapshot!
      example.run
    end
  ensure
    Syrus::SpecSupport::BundledPlugins.distrust_plugin_record_snapshot! unless Syrus::SpecSupport::BundledPlugins.transactional?(example)
    # Local after hooks commonly reset the registry. Restore after they finish
    # as well so teardown and process-level hooks cannot observe an empty
    # provider list between examples.
    Syrus::PluginRegistry.restore(snapshot) if snapshot
    # The memoized coworker tool surface depends on plugin enablement; don't
    # let one example's plugin state leak into the next.
    McpToolRegistry.reset_coworker_surface! if defined?(McpToolRegistry)
    # Chat tool parity memoizes its participants from the installed plugin
    # set. An example that stubs or resets the registry and happens to be the
    # first to ask fixes that set for the rest of the process -- a later
    # coworker chat then lists no coworker tools.
    Mcp::ChatToolParity.reset! if defined?(Mcp::ChatToolParity)
    # Families plugins define at load time (mail, personal_calendar) are not
    # built-ins, so an example that resets the registry to built-ins dropped
    # them for the rest of the process and the generated plugin docs came out
    # different depending on spec order.
    Syrus::Plugin::Family.restore_snapshot!(family_snapshot) if family_snapshot
    Syrus::Plugin::Ecosystem.restore_definition! if defined?(Syrus::Plugin::Ecosystem)
    Syrus::Plugin::Toolkit.restore_definition! if defined?(Syrus::Plugin::Toolkit)
    Syrus::Plugin::Surface.restore_definition! if defined?(Syrus::Plugin::Surface)
    Syrus::Plugin::ChatIntegration.restore_definition! if defined?(Syrus::Plugin::ChatIntegration)
    Syrus::Plugin::ReviewContributions.restore_definition! if defined?(Syrus::Plugin::ReviewContributions)
    Syrus::Plugin::Policy.restore_definition! if defined?(Syrus::Plugin::Policy)
    Syrus::Plugin::Lifecycle.restore_definition! if defined?(Syrus::Plugin::Lifecycle)
    Syrus::Plugin::DataPolicy.restore_definition! if defined?(Syrus::Plugin::DataPolicy)
  end
end
