module Admin
  class PluginDisableGuard
    Blocker = Data.define(:kind, :label, :count)

    class Blocked < StandardError
      attr_reader :blockers

      def initialize(blockers)
        @blockers = blockers
        super(blockers.map(&:label).join(", "))
      end
    end

    def self.blockers_for(manifest)
      new(manifest).blockers
    end

    def self.ensure_disableable!(manifest)
      blockers = blockers_for(manifest)
      raise Blocked, blockers if blockers.any?
    end

    # Currently-enabled plugins that depend (transitively) on `manifest`. This is
    # a warn-and-confirm signal, not a hard block: disabling `manifest` is still
    # allowed, but the caller should confirm before cascading the disable through
    # these plugins too (see Api::V1::Admin::PluginsController#disable).
    def self.dependents_for(manifest)
      new(manifest).dependents
    end

    def initialize(manifest)
      @manifest = manifest
    end

    def blockers
      @blockers ||= begin
        result = []
        result.concat(agent_provider_blockers)
        result.concat(chat_provider_blockers)
        result.concat(input_source_blockers)
        result.concat(source_control_blockers)
        result.concat(repository_content_blockers)
        result.concat(workflow_kind_blockers)
        result
      end
    end

    def dependents
      @dependents ||= PluginDependencyGraph.new.dependents_for(manifest.name).select do |name|
        PluginRecord.find_by(name: name)&.effective_enabled?
      end
    end

    private

    attr_reader :manifest

    # Repositories pick providers only through enabled repository-scoped routing
    # rules, so those rules are what keep a provider in use.
    def repository_rules_using_provider(key)
      ProviderRoutingRule.where(scope_type: "repository", enabled: true).count do |rule|
        rule.action_candidates.any? { |candidate| candidate.to_h.stringify_keys["provider"] == key }
      end
    end

    def agent_provider_blockers
      providers(:agent_provider).flat_map do |provider|
        key = provider.provider_key
        [
          blocker(:configured_users, "Configured users use #{provider.display_name}", User.where(agent_provider: key).count),
          blocker(:configured_repositories, "Repository routing rules use #{provider.display_name}", repository_rules_using_provider(key)),
          blocker(:open_jobs, "Open jobs use #{provider.display_name}", Job.open_threads.where(agent_provider: key).count),
          blocker(:active_workflows, "Active workflows use #{provider.display_name}", WorkUnits::Ownership.active_workflow_count(agent_provider: key))
        ].compact
      end
    end

    def chat_provider_blockers
      providers(:chat_provider).flat_map do |provider|
        key = provider.provider_key
        [
          blocker(:configured_chats, "Chats are pinned to #{provider.display_name}", ChatSession.where(chat_provider: key).count),
          blocker(:configured_users, "Configured users use #{provider.display_name} for chat", User.where(chat_provider: key).count)
        ].compact
      end
    end

    def input_source_blockers
      providers(:input_source).filter_map do |provider|
        blocker(:configured_input_sources, "Configured input sources use #{provider.name}", InputSource.where(type: provider.name).count)
      end
    end

    def source_control_blockers
      providers(:source_control_provider).filter_map do |provider|
        next unless provider.respond_to?(:available_for?)

        count = Repository.active.count { |repository| provider.available_for?(repository) }
        blocker(:configured_repositories, "Repositories use #{provider.display_name} source-control operations", count)
      end
    end

    # Disabling a content provider is fine while every repository it serves
    # has another one; it is blocked only for repositories it would leave with
    # no way to read their files (RepositoryContent would raise NoProvider).
    # The others are asked with this plugin already gone, so a mirror that
    # only works with this plugin's credentials does not count as another.
    def repository_content_blockers
      own = providers(:repository_content_provider)
      return [] if own.empty?

      own.filter_map do |provider|
        count = Repository.active.count do |repository|
          next false unless provider.available_for?(repository)

          RepositoryContent.without_providers(own) do
            RepositoryContent.provider_classes.none? { |other| other.available_for?(repository) }
          end
        end
        blocker(:configured_repositories, "Repositories read their files only through #{provider.display_name}", count)
      end
    end

    # Disabling a plugin removes its job, workflow and step kinds from the kind
    # registries, and with them the handler and WorkDefinition that work of
    # those kinds needs to finish or even be cancelled. So active work of the
    # plugin's own kinds keeps it on, like active workflows keep an agent
    # provider on (formal/SyrusModel/PluginDisableRecovery.lean). A blocked
    # Workflow counts: answering the question it waits on resumes it to running
    # with no kind check. An open Job of the plugin's kind counts too: once its
    # kind is gone it is no longer an infrastructure Job, and finishing it
    # would leave it awaiting review instead of closing it.
    ACTIVE_WORKFLOW_STATES = %w[queued blocked running].freeze

    def workflow_kind_blockers
      kind_providers = providers(:workflow_kinds)
      return [] if kind_providers.empty?

      job_kinds = contributed_kinds(kind_providers, :job_kinds)
      trigger_kinds = contributed_kinds(kind_providers, :trigger_kinds)
      step_kinds = contributed_kinds(kind_providers, :step_kinds)
      active = Workflow.where(state: ACTIVE_WORKFLOW_STATES)
      [
        job_kinds.any? ? blocker(
          :open_jobs,
          I18n.t("api.admin.plugin_disable.jobs_of_kind_open", plugin: manifest.name),
          Job.open_threads.where(kind: job_kinds).count
        ) : nil,
        trigger_kinds.any? ? blocker(:active_workflows, "Active workflows are of #{manifest.name}'s kinds", active.where(trigger_kind: trigger_kinds).count) : nil,
        step_kinds.any? ? blocker(
          :active_workflows,
          I18n.t("api.admin.plugin_disable.workflow_steps_in_flight", plugin: manifest.name),
          active.joins(:steps).where(steps: { kind: step_kinds }).distinct.count
        ) : nil
      ].compact
    end

    def contributed_kinds(kind_providers, provider_method)
      kind_providers.flat_map do |provider|
        provider = provider.constantize if provider.is_a?(String)
        next [] unless provider.respond_to?(provider_method)

        Array(provider.public_send(provider_method)).map { |attrs| attrs.to_h.symbolize_keys[:kind].to_s }
      end.uniq
    end

    def providers(extension_point)
      if Syrus::Plugin::ServiceProvider::FAMILY_FOR.key?(extension_point.to_sym)
        return Syrus::Plugin::ServiceProvider.for_manifest(manifest, extension_point)
      end

      Syrus::PluginRegistry.manifest_providers_for(manifest, extension_point)
    end

    def blocker(kind, label, count)
      count.positive? ? Blocker.new(kind: kind.to_s, label: label, count: count) : nil
    end
  end
end
