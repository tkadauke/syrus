module Api
  module V1
    module App
      module Admin
        class PluginInstallerController < BaseController
          rescue_from PluginInstaller::Error, ActiveRecord::RecordInvalid, ArgumentError do |error|
            render_error("invalid_plugin_package", error.message, status: :unprocessable_content)
          end

          rescue_from PluginInstaller::AmbiguousRelease do |error|
            render json: { error: { code: "plugin_release_ambiguous", message: error.message, registries: error.registries } },
              status: :unprocessable_content
          end

          HANDOFF_COMMANDS = {
            "index" => %w[confirmChanges deleteRelease],
            "confirm" => %w[confirmChanges],
            "destroy_release" => %w[deleteRelease],
            "registries" => %w[editRegistry removeRegistry],
            "update_registry" => %w[editRegistry],
            "destroy_registry" => %w[removeRegistry]
          }.freeze

          before_action :load_installer_target, only: %i[index confirm destroy_release],
            if: -> { params.key?(:command) || params.key?(:target) }
          around_action :with_registry_target, only: %i[registries update_registry destroy_registry],
            if: -> { params.key?(:command) || params.key?(:target) }

          rescue_from Syrus::Host::Actions::Stale, PluginInstaller::StaleChange do
            render_error("stale_target", I18n.t("api.release_actions.stale"), status: :conflict)
          end

          def index = render(json: payload)

          def catalog
            result = PluginRegistrySearch.new.search(params[:q])
            entries = result.entries
            entries = entries.select { |entry| [ entry.registry_name, entry.registry_id.to_s ].include?(params[:registry]) } if params[:registry].present?
            render json: { configured: true, error: result.errors.values.first, errors: result.errors, stale: result.stale.any?,
              stale_registries: result.stale, entries: entries.map(&:to_h) }
          end

          def registries
            sources = @registry ? [ @registry ] : PluginRegistry.sources
            source_ids = sources.filter_map(&:id)
            release_counts = PluginRelease.where(plugin_registry_id: source_ids).group(:plugin_registry_id).count
            render json: { registries: sources.map do |source|
              serialize_registry(source).merge(entry_count: release_counts.fetch(source.id, 0),
                error: source.configuration_error, stale: false)
            end }
          end

          def create_registry
            registry = PluginRegistry.find_by(url: params.require(:url))
            if registry&.removed_at?
              registry.update!(name: params.require(:name), enabled: true, environment_managed: false,
                removed_at: nil, created_by: Current.user)
            else
              registry = PluginRegistry.create!(name: params.require(:name), url: params.require(:url), enabled: true,
                created_by: Current.user)
            end
            render json: serialize_registry(registry), status: :created
          end

          def update_registry
            registry = @registry || PluginRegistry.active.find(params[:id])
            raise PluginInstaller::Error, "environment-provided registries are read-only" if registry.read_only?
            registry.update!(enabled: ActiveModel::Type::Boolean.new.cast(params.require(:enabled)))
            render json: serialize_registry(registry)
          end

          def destroy_registry
            registry = @registry || PluginRegistry.active.find(params[:id])
            raise PluginInstaller::Error, "the canonical registry can be disabled but not removed" if registry.canonical?
            raise PluginInstaller::Error, "environment-provided registries are read-only" if registry.read_only?
            registry.update!(enabled: false, removed_at: Time.current)
            head :no_content
          end

          def stage
            change = installer.stage_archive!(params.require(:archive), signature: params[:signature])
            render json: serialize_change(change), status: :created
          end

          def stage_remove
            change = installer.stage_remove!(params.require(:name))
            render json: serialize_change(change), status: :created
          end

          def stage_release
            change = if params[:release_id].present?
              release = stored_releases.find(params[:release_id])
              release.with_lock { installer.stage_stored!(release) }
            else
              installer.stage_release!(params.require(:name), version: params[:version], registry: params[:registry])
            end
            render json: serialize_change(change), status: :created
          end

          def confirm
            change = @installer_target || PluginChange.pending.find(params[:id])
            payload = { restart_required: true, apply_path: "/api/v1/app/admin/plugin_installer/apply" }
            installer.confirm!(change, expected_updated_at: @installer_target&.updated_at) do |error|
              payload[:restart_required] = false
              payload[:error] = { code: "plugin_change_saved", message: error.message }
            end
            render json: payload.merge(change: serialize_change(change))
          rescue PluginInstaller::StaleChange
            raise
          rescue StandardError => error
            raise unless change && PluginChange.exists?(id: change.id, status: "confirmed", confirmed_by: Current.user)

            Rails.error.report(error, handled: true)
            render_error("plugin_change_saved", error.message, status: :internal_server_error)
          end

          def discard
            change = PluginChange.pending.find(params[:id])
            change.with_lock do
              raise ActiveRecord::RecordNotFound unless change.status == "pending"
              change.update!(status: "superseded")
            end
            head :no_content
          end

          def destroy_release
            release = @installer_target || stored_releases.find(params[:id])
            reviewed_at = @installer_target&.updated_at
            release.with_lock do
              raise Syrus::Host::Actions::Stale if reviewed_at && release.updated_at != reviewed_at
              if release.plugin_installations.exists? || PluginChange.pending.exists?(plugin_release: release) || publication_status != "published"
                return render_error("plugin_release_in_use", I18n.t("server.errors.plugin_release.in_use"), status: :conflict)
              end
              PluginChange.where(plugin_release: release).update_all(plugin_release_id: nil)
              release.destroy!
            end
            head :no_content
          end

          def publish
            PluginDesiredState::Publisher.publish!
            head :no_content
          rescue StandardError => error
            Rails.error.report(error, handled: true)
            render_error("plugin_publish_failed", error.message, status: :internal_server_error)
          end

          def apply
            state = PluginDesiredState.current
            state.with_lock do
              if params.key?(:revision) && (params[:revision] != state.revision || state.revision <= state.apply_revision.to_i)
                return render_error("stale_target", I18n.t("api.release_actions.stale"), status: :conflict)
              end
              unless publication_status(state) == "published"
                return render_error("plugin_unpublished", I18n.t("server.errors.plugin_release.unpublished"), status: :conflict)
              end
              render json: PluginDesiredState::ApplyChanges.new(actor: Current.user).call, status: :accepted
            end
          rescue StandardError => error
            Rails.error.report(error, handled: true)
            render_error("plugin_apply_failed", error.message, status: :internal_server_error)
          end

          def export_lockfile
            send_data PluginLockfile.export, filename: "syrus-plugins.lock.yml", type: "application/yaml"
          end

          def import_lockfile
            changes = PluginLockfile.import!(params.require(:lockfile).read, actor: Current.user)
            render json: { changes: changes.map { |change| serialize_change(change) } }, status: :created
          end

          private

          def installer = PluginInstaller.new(actor: Current.user)

          def load_installer_target
            @installer_target = resolve_handoff
          end

          def with_registry_target
            PluginRegistry.transaction do
              @registry = resolve_handoff(lock: !request.get?)
              yield
            end
          end

          def resolve_handoff(lock: false)
            command = params[:command]
            unless HANDOFF_COMMANDS.fetch(action_name).include?(command) && Current.user.id.to_s == params[:account].to_s &&
                !Current.delegated_repository_ids && ::Actions::Catalog.owner("core.releases") == ::Actions::Providers::Releases
              raise Syrus::Host::Actions::Stale
            end

            identity = ::Actions::Catalog.identity(params.expect(target: %i[type id revision]).to_h)
            record, = ::Actions::Providers::Releases.new.resolve!(command, identity, lock:)
            raise Syrus::Host::Actions::Stale unless request.get? || record.id.to_s == params[:id]

            record
          end

          def serialize_registry(source)
            cache = WorkflowWorkspace.data_root.join("plugin-registries", source.cache_key)
            refreshed_at = cache.join("refreshed-at")
            { id: source.id, name: source.name, url: source.url, enabled: source.enabled?, canonical: source.canonical?,
              read_only: source.read_only?, last_refresh_at: refreshed_at.exist? ? refreshed_at.mtime : nil,
              healthy: cache.join("index", "index.json").exist? }
          end

          def stored_releases = PluginRelease.where(source: %w[upload registry])

          def publication_status(state = PluginDesiredState.current)
            PluginDesiredState::Publisher.new(service: ActiveStorage::Blob.service).publication_status(state.revision)
          end

          def serialize_release(release)
            { id: release.id, digest: release.content_digest, name: release.name, version: release.version, source: release.source, trust_label: release.trust_label }
          end

          def payload
            if @installer_target
              state = PluginDesiredState.current
              return {
                publication: publication_status(state), revision: state.revision, apply_required: false, installations: [],
                pending_changes: params[:command] == "confirmChanges" ? [ serialize_change(@installer_target) ] : [],
                available_releases: params[:command] == "deleteRelease" ? [ serialize_release(@installer_target) ] : []
              }
            end

            installations = PluginInstallation.includes(:plugin_release).order(:plugin_name).to_a
            records = PluginRecord.where(name: installations.map(&:plugin_name)).index_by(&:name)
            installed_by_name = installations.index_by(&:plugin_name)
            manifests = capability_manifests(installations.map(&:plugin_release_id))
            state = PluginDesiredState.current
            publication = publication_status(state)
            loaded = Syrus::PluginRegistry.all_plugins.index_by(&:name)
            {
              publication:, revision: state.revision,
              apply_required: publication == "published" && state.revision > state.apply_revision.to_i,
              installations: installations.map do |installation|
                name = installation.plugin_name
                serialize_installation(installation, records[name], loaded[name], publication)
              end,
              pending_changes: PluginChange.pending.includes(:plugin_release).order(:created_at).map do |change|
                serialize_change(change, installed_by_name:, manifests:)
              end,
              available_releases: stored_releases.includes(:plugin_registry)
                .where.not(id: installations.map(&:plugin_release_id)).order(:name, :version)
                .reject { |release| Syrus::PluginPackage::TrustStore.for_release(release).revoked?(release) }.map { |release| serialize_release(release) }
            }
          end

          def serialize_installation(installation, record, manifest, publication)
            release = installation.plugin_release
            health = if installation.fleet_quarantined? || record&.last_error_at?
              "degraded"
            elsif !installation.enabled_for_sync?
              "disabled"
            elsif manifest&.version != release.version
              "pending_restart"
            elsif !manifest.loaded || !plugin_health.healthy?(installation.plugin_name)
              "degraded"
            elsif !record
              "pending_restart"
            else
              "healthy"
            end
            health = publication unless publication == "published" || release.source == "bundled"
            { name: installation.plugin_name, version: release.version, release_id: release.id, source: release.source,
              trust_label: release.trust_label, digest: release.content_digest, health: }
          end

          def plugin_health
            @plugin_health ||= Syrus::PluginRegistry.health
          end

          def serialize_change(change, installed_by_name: nil, manifests: nil)
            installation = installed_by_name ? installed_by_name[change.plugin_name] : PluginInstallation.find_by(plugin_name: change.plugin_name)
            previous = installation&.plugin_release
            current = change.plugin_release
            before = if previous
              manifests ? manifests.fetch(previous.id, {}) : capability_manifest(previous)
            else
              {}
            end
            after = change.remove? ? {} : change.capability_manifest
            { id: change.id, name: change.plugin_name, action: change.action, status: change.status,
              release_id: current&.id, version: current&.version, source: current&.source, trust_label: current&.trust_label,
              capability_manifest: after, capability_diff: manifest_diff(before, after) }
          end

          def capability_manifest(release)
            PluginChange.where(plugin_release: release, status: "confirmed").order(:confirmed_at).last&.capability_manifest || {}
          end

          def capability_manifests(release_ids)
            PluginChange.where(plugin_release_id: release_ids, status: "confirmed").order(:confirmed_at).each_with_object({}) do |change, result|
              result[change.plugin_release_id] = change.capability_manifest
            end
          end

          def manifest_diff(before, after)
            (before.keys | after.keys).index_with do |key|
              old_values, new_values = Array(before[key]), Array(after[key])
              { added: new_values - old_values, removed: old_values - new_values }
            end.reject { |_key, delta| delta[:added].empty? && delta[:removed].empty? }
          end
        end
      end
    end
  end
end
