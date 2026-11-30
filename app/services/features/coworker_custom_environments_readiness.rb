module Features
  class CoworkerCustomEnvironmentsReadiness
    Check = Data.define(:key, :healthy, :message)
    REQUIRED_PLUGINS = %w[coworkers container_execution].freeze
    REQUIRED_QUEUES = %w[runtime_image_builds control_plane cleanup].freeze

    def self.call = new.call

    def call
      checks = [ plugins, registry, namespaces, builder, egress, scanner, standard_base,
                worker, queues, retention ]
      { healthy: checks.all?(&:healthy), checks: checks.map(&:to_h) }
    rescue StandardError => error
      Rails.logger.warn("[CoworkerCustomEnvironmentsReadiness] #{error.class}: #{error.message}")
      { healthy: false, checks: [ Check.new(key: "readiness", healthy: false, message: "Readiness could not be determined.").to_h ] }
    end

    private

    def check(key, healthy, healthy_message, unhealthy_message)
      Check.new(key:, healthy:, message: healthy ? healthy_message : unhealthy_message)
    end

    def plugins
      manifests = Syrus::PluginRegistry.all_plugins.index_by(&:name)
      missing = REQUIRED_PLUGINS.reject { |name| manifests.key?(name) }
      disabled = REQUIRED_PLUGINS.select { |name| manifests[name] && !manifests[name].enabled? }
      unhealthy = REQUIRED_PLUGINS.select do |name|
        manifests[name]&.enabled? && !Syrus::PluginRegistry.health.healthy?(name)
      end
      remediation = []
      remediation << "install: #{missing.join(', ')}" if missing.any?
      remediation << "enable: #{disabled.join(', ')}" if disabled.any?
      remediation << "repair: #{unhealthy.join(', ')}" if unhealthy.any?
      check("plugins", missing.empty? && disabled.empty? && unhealthy.empty?, "Required plugins are installed, enabled, and healthy.",
            "Required plugin action: #{remediation.join('; ')}.")
    end

    def registry
      configuration = RuntimeImages::OciRegistry::Configuration.from_env
      roles = RuntimeImages::OciRegistry::Configuration::ROLES
      missing = configuration ? roles.reject { |role| configuration.credential?(role) } : roles
      check("registry", configuration.present? && missing.empty?, "Registry and role-scoped credentials are configured.",
            "Configure the runtime image registry and #{missing.join(', ')} credentials.")
    end

    def namespaces
      present = RuntimeImageNamespace.where(owner_kind: "syrus_base", owner_ref: "coworker-base").exists?
      check("namespaces", present, "The standard-base namespace exists.", "Create the standard-base runtime image namespace.")
    end

    def builder
      healthy = RuntimeImages::Builds.builder_available? && RuntimeImages::Builds::Config.worker_confined?
      check("builder", healthy, "The isolated builder is configured.", "Configure a confined isolated builder.")
    end

    def egress
      healthy = RuntimeImageBuildNetworkRule.enabled.exists?
      check("egress", healthy, "The build egress allowlist is configured.", "Configure at least one build egress rule.")
    end

    def scanner
      latest = RuntimeImageScanEvidence.maximum(:scanned_at)
      healthy = latest.present? && latest >= 24.hours.ago
      check("scanner", healthy, "Scanner databases produced current evidence.", "Refresh scanner databases and produce scan evidence.")
    end

    def standard_base
      definition_valid = RuntimeImages::CoworkerBase.validate.empty?
      releases_ready = RuntimeImages::CoworkerBase.platforms.all? do |platform|
        RuntimeImages::BaseReleases.new.launch_state(platform:).ready?
      end
      check("standard_base", definition_valid && releases_ready, "A compatible standard base is active.",
            "Publish and promote a compatible standard base for every supported platform.")
    end

    def worker
      workers = InstanceVersion.fresh.where(role: "worker").to_a
      healthy = workers.any? do |instance|
        capabilities = instance.capabilities || {}
        diagnostics = (instance.capability_diagnostics || {}).fetch("runtime_image", {})
        Array(capabilities["runtime"]).include?("confined_coworker") &&
          diagnostics["registry_access"] == "ok" && diagnostics["cache_integrity"] == "ok" &&
          diagnostics["base_abi_compatible"] == true && diagnostics["termination_support"] == true &&
          diagnostics["scratch_executable"] == false && diagnostics["confinement"] == true
      end
      check("worker", healthy, "A verified confined worker is ready.",
            "Bring up a confined worker with registry, cache, ABI, scratch, and termination probes passing.")
    end

    def queues
      missing = REQUIRED_QUEUES.reject { |queue| InstanceVersion.worker_queue_live?(queue) }
      check("queues", missing.empty?, "Required queues have live consumers.", "Start live consumers for: #{missing.join(', ')}.")
    end

    def retention
      keys = %i[runtime_image runtime_image_pull_event runtime_image_audit_event runtime_image_verification_evidence]
      missing = keys.reject do |key|
        setting = RetentionPolicySetting.for(RetentionPolicyRegistry.fetch(key))
        setting.retention_seconds.present? && setting.retention_seconds.positive?
      end
      check("retention", missing.empty?, "Runtime image retention is configured.",
            "Configure bounded retention for: #{missing.join(', ')}.")
    end
  end
end
