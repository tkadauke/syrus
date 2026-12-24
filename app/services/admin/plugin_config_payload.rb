module Admin
  # Builds the config schema + current values response for a single plugin.
  # Used by the dedicated GET /plugins/:name/config endpoint and included
  # inline in the full PluginsPayload list.
  #
  # For :secret_env entries the value is never read from the DB; the response
  # returns { "present" => bool } based on whether the declared env var is set.
  # `credential` values are stored as the credential name or id. All other types return the stored value from PluginRecord#config["settings"],
  # falling back to the schema's :default when no value has been saved yet.
  class PluginConfigPayload
    HISTORY_LIMIT = 20

    # `user:` adds `credential_options` (non-secret metadata for `credential`
    # entries, keyed by config key); `history: true` adds `config_history`.
    def initialize(manifest, record, user: nil, history: false)
      @manifest = manifest
      @record = record
      @user = user
      @history = history
    end

    def as_json(*)
      payload = {
        config_schema: schema_payload,
        config: config_values
      }
      payload[:credential_options] = credential_options if @user && credential_entries.any?
      payload[:config_history] = config_history if @history
      payload
    end

    private

    def credential_entries
      Array(@manifest&.config_schema).select { |entry| entry[:type].to_s == "credential" }
    end

    def credential_options
      credential_entries.each_with_object({}) do |entry, options|
        options[entry[:key].to_s] = Admin::PluginCredentialOptions.for(user: @user, credential_type: entry[:credential_type])
      end
    end

    def config_history
      return [] unless @manifest

      PluginConfigAuditEvent.for_plugin(@manifest.name).recent_first.limit(HISTORY_LIMIT).map(&:as_history_json)
    end

    def schema_payload
      Array(@manifest&.config_schema).map { |entry| entry.transform_keys(&:to_s) }
    end

    def config_values
      schema = Array(@manifest&.config_schema)
      settings = @record&.config.to_h.dig("settings") || {}

      schema.each_with_object({}) do |entry, values|
        key = entry[:key].to_s
        if entry[:type].to_s == "secret_env"
          values[key] = { "present" => ENV[entry[:env_var].to_s].present? }
        else
          values[key] = settings.key?(key) ? settings[key] : entry[:default]
        end
      end
    end
  end
end
