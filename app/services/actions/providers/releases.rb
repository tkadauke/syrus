module Actions
  module Providers
    class Releases
      KEY = "releases"
      GLOBAL = %w[addRegistry stageInstallation exportLockfile importLockfile reconcileImages auditImages publishWorker].freeze
      FLEET = %w[applyState publishRelease applyRelease].freeze
      Stale = Syrus::Host::Actions::Stale

      def self.discover(context)
        return {} unless context.user.admin?

        new.discover(context)
      end

      def self.lookup(key, query, context)
        return [] unless context.user.admin? && !context.cancelled?

        new.lookup(key, query, context.limit, context)
      end

      def discover(context)
        rows = GLOBAL.index_with(true)
        FLEET.each { |key| rows[key] = fleet_status(key) }
        rows["advance"] = desired.present? || I18n.t("api.release_actions.no_version")
        targets.each do |key, target|
          break if context.cancelled?

          rows[key] = target.choices(target.scope, 1, context).any? || I18n.t("api.release_actions.no_target")
        end
        if context.current&.fetch(:type) == "plugin"
          record = targets.fetch("configure").scope.find_by(id: context.current[:id])
          rows.delete("configure") unless record && Catalog.identity(targets.fetch("configure").choice(record)) == context.current
        end
        rows["drain"] = I18n.t("api.release_actions.no_version") if desired.blank?
        rows["deleteRelease"] = I18n.t("api.release_actions.no_apply") unless publication == "published"
        rows["clearQuarantine"] = true if quarantines.any?
        rows
      end

      def lookup(key, query, limit, context = nil)
        if key == "clearQuarantine"
          return quarantines.select { |name, _| name.downcase.include?(query.downcase) }.first(limit).map do |name, reason|
            quarantine_choice(name, reason)
          end
        end
        target = targets[key]
        return [] unless target

        scope = target.scope
        if query.present?
          match = "%#{ApplicationRecord.sanitize_sql_like(query, "!")}%"
          columns = target.columns.map { |column| "#{column} LIKE :q ESCAPE '!'" }
          scope = scope.where(columns.join(" OR "), q: match)
        end
        target.choices(scope, limit, context)
      end

      def resolve!(key, identity, lock: false)
        if GLOBAL.include?(key) || FLEET.include?(key) || key == "advance"
          raise Stale if identity || (FLEET.include?(key) && fleet_status(key) != true) || (key == "advance" && desired.blank?)

          return [ nil, nil ]
        end
        raise Stale unless identity
        raise Stale if key == "deleteRelease" && publication != "published"

        if key == "clearQuarantine"
          name = identity[:id]
          choice = quarantine_choice(name, quarantines.fetch(name) { raise Stale })
        else
          target = targets.fetch(key) { raise Stale }
          record = target.scope.lock(lock).find_by(id: identity[:id]) || raise(Stale)
          choice = target.choice(record)
        end
        raise Stale unless choice && Catalog.identity(choice) == identity

        [ record, choice ]
      end

      def desired = @desired ||= MacosWorkerRelease.desired_git_sha

      private

      Target = Data.define(:type, :scope, :columns, :label, :version) do
        def choices(relation, limit, context)
          relation.find_each(order: :desc, batch_size: Catalog::MAX).lazy
            .take_while { !context&.cancelled? }
            .filter_map { |record| choice(record) }.first(limit)
        end

        def choice(record)
          text = label.call(record)
          return if text.blank?

          row = { type:, id: record.id.to_s, revision: version.call(record), label: text.truncate(256) }
          row if Catalog.identity(row)
        end
      end

      def target(type, scope, *columns, version: ->(row) { row.updated_at.utc.iso8601(6) }, &label)
        Target.new(type, scope, columns, label, version)
      end

      def quarantines
        safety = Syrus::PluginBootSafety.default
        @quarantines ||= safety.local_quarantines.select { |name, _| safety.locally_clearable?(name) }
      end

      def quarantine_choice(name, reason)
        { type: "quarantine", id: name, revision: Digest::SHA256.hexdigest(reason.to_s), label: name }
      end

      def state
        @state ||= PluginDesiredState.find_by(singleton_key: PluginDesiredState::SINGLETON_KEY) || PluginDesiredState.new(revision: 0)
      end

      def publication
        @publication ||= PluginDesiredState::Publisher.new(service: ActiveStorage::Blob.service).publication_status(state.revision)
      end

      def fleet_status(key)
        return (publication == "unpublished" || I18n.t("api.release_actions.no_publish")) if key == "publishRelease"

        (publication == "published" && state.revision > state.apply_revision.to_i) || I18n.t("api.release_actions.no_apply")
      end

      def targets
        @targets ||= begin
          plugins = Syrus::PluginRegistry.all_plugins.select do |manifest|
            manifest.enabled? && manifest.loaded && manifest.config_schema.any? { |field| field[:type].to_s != "secret_env" }
          end
          registries = PluginRegistry.active.where(environment_managed: false)
          pending = PluginChange.pending
          changes = target("change", pending.includes(:plugin_release), "plugin_name") do |row|
            "#{row.plugin_name} #{row.plugin_release&.version} · #{row.action} ##{row.id}"
          end
          stored = PluginRelease.where(source: %w[registry upload])
            .where.not(id: PluginInstallation.select(:plugin_release_id))
            .where.not(id: pending.where.not(plugin_release_id: nil).select(:plugin_release_id)).includes(:plugin_registry)
          release = lambda do |scope|
            target("release", scope, "name", "version") do |row|
              "#{row.name} #{row.version} · #{row.content_digest}" unless Syrus::PluginPackage::TrustStore.for_release(row).revoked?(row)
            end
          end
          base = lambda do |scope, launch: false|
            scope = scope.where(runtime_image_id: RuntimeImage.pullable.select(:id)) if launch
            target("base", scope.includes(:runtime_image), "platform", "status", "id") do |row|
              next if launch && RuntimeImages::BaseReleases.new.compatibility_problems(row).any?

              "##{row.id} · #{row.platform} · #{row.status} · #{row.digest} · #{row.supported_until&.iso8601}"
            end
          end
          drain = lambda do |scope|
            version = ->(row) { [ row.updated_at.utc.iso8601(6), row.desired_git_sha ].join("/") }
            target("drain", scope, "hostname", "worker_storage_key", version:) do |row|
              "#{row.hostname} · #{row.worker_storage_key} · #{row.state} · #{row.desired_git_sha}"
            end
          end
          forceable = MacosWorkerDrain.blocking_admission.where(force_terminate_at: nil, desired_git_sha: desired)
          forceable = forceable.none if desired.blank?
          artifacts = ActiveStorage::Blob.where("key LIKE ?", "#{MacosWorkerRelease.key("")}%")
          artifacts = artifacts.where.not(key: MacosWorkerRelease.key(desired)) if desired.present?
          workers = InstanceVersion.fresh.where(role: "worker").where("capabilities LIKE ?", "%macos%")
            .where.not(hostname: MacosWorkerDrain.active.where.not(hostname: nil).select(:hostname))
          {
            "configure" => target("plugin", PluginRecord.where(enabled: true, name: plugins.map(&:name)), "name", &:name),
            "editRegistry" => target("registry", registries, "name", &:name),
            "removeRegistry" => target("registry", registries.where.not(url: PluginRegistry::CANONICAL_URL), "name", &:name),
            "stageRemoval" => target("installation", PluginInstallation.includes(:plugin_release).where.not(plugin_name: pending.select(:plugin_name)), "plugin_name") do |row|
              "#{row.plugin_name} #{row.plugin_release.version}"
            end,
            "stageRelease" => release.call(stored.where.not(name: pending.select(:plugin_name))),
            "confirmChanges" => changes,
            "discardChanges" => changes,
            "deleteRelease" => release.call(stored),
            "cancelBuild" => target("build", RuntimeImageBuildRequest.live.where(cancel_requested_at: nil), "platform", "id", "source_digest") do |row|
              "##{row.id} · #{row.platform} · #{row.state} · #{row.source_digest}"
            end,
            "activate" => target("artifact", artifacts, "key", version: ->(blob) { blob.metadata["sha256"] }) do |blob|
              sha = blob.metadata["git_sha"]
              "#{sha} · #{blob.metadata["sha256"]}" if MacosWorkerRelease::GIT_SHA_PATTERN.match?(sha.to_s) && blob.key == MacosWorkerRelease.key(sha) && blob.metadata["signature"].present?
            end,
            "drain" => target("worker", workers, "hostname", version: ->(row) { [ row.started_at&.iso8601(6), row.version, desired ].join("/") }) do |row|
              "#{row.hostname} · #{row.version} → #{desired}" if desired.present? && MacosWorkerRelease.macos_worker?(row)
            end,
            "clearRollout" => drain.call(MacosWorkerDrain.active),
            "forceTerminate" => drain.call(forceable),
            "promote" => base.call(CoworkerBaseRelease.candidates, launch: true),
            "rollback" => base.call(CoworkerBaseRelease.retired, launch: true),
            "revoke" => base.call(CoworkerBaseRelease.where.not(status: "revoked")),
            "support" => base.call(CoworkerBaseRelease.where.not(status: "revoked"))
          }
        end
      end
    end
  end
end
