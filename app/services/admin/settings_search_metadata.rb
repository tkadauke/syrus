module Admin
  # Only declarations and opaque record IDs belong in the local search index.
  # In particular, never serialize form payloads, credential choices or defaults.
  class SettingsSearchMetadata
    def initialize(features:)
      @features = features
    end

    def as_json(*)
      {
        tables: RetentionPolicyRegistry.definitions.map { |row| { key: row.key, table_name: row.table_name, archivable: row.archivable } },
        policy: CoworkerEnvironmentPolicy::DEFAULTS.flat_map do |section, fields|
          fields.keys.map { |key| section == "scratch" ? "scratch_#{key}" : key }
        end,
        severities: CoworkerEnvironmentPolicy::SEVERITIES,
        sources: RuntimeImages::BuildNetwork::SourceClass.registry.values.map do |klass|
          source = klass.new
          { key: klass.key, path_scoped: source.path_scoped?, ecosystem_configurable: source.ecosystem_configurable?, requirable: source.requirable? }
        end,
        rules: RuntimeImageBuildNetworkRule.pluck(:id, :source_class),
        features: @features.map { |item| item.slice(:slug, :name, :name_i18n_key, :experimental) },
        plugins: Syrus::PluginRegistry.all_plugins.map { |manifest| plugin(manifest) },
        registries: PluginRegistry.active.where(environment_managed: false).ids,
        users: User.ids,
        teams: teams
      }
    end

    private

    def teams
      ids = TeamPolicy::Scope.new(Current.user, Team).resolve.ids
      members = TeamMembership.where(team_id: ids).order(:id).pluck(:team_id, :id).group_by(&:first)
      ids.map { |id| { id:, per_page: TeamSerialization::MEMBERSHIPS_PER_PAGE, members: members.fetch(id, []).map(&:last) } }
    end

    def plugin(manifest)
      fields = manifest.enabled? && manifest.loaded ? Array(manifest.config_schema) : []
      {
        name: manifest.name, label: Navigation::FrontendText.t(manifest.display_name_i18n_key, plugin: manifest.name) || manifest.display_name.presence || manifest.name.to_s.titleize,
        label_key: manifest.display_name_i18n_key, toggle: manifest.disableable? || !manifest.enabled?,
        experimental: manifest.experimental?,
        fields: fields.filter_map do |field|
          next if field[:type].to_s == "secret_env"
          key = field[:key].to_s
          next unless /\A[a-zA-Z0-9_.-]+\z/.match?(key)
          reference = field[:label_key] || "#{manifest.name}:admin_config.#{key}"
          label = Navigation::FrontendText.t(reference, plugin: manifest.name) || field[:label].presence || key
          { key:, label: }
        end
      }
    end
  end
end
