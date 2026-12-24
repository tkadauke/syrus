module Admin
  # Validates, coerces, persists and audits an operator's plugin settings change.
  # Shared by the session-auth SPA controller and the token-auth admin API so the
  # two cannot drift.
  #
  # Only keys declared in the plugin's config_schema are considered and
  # :secret_env entries are never writable, so unknown and secret keys are
  # dropped silently. Values are coerced by schema type; a submitted value that
  # cannot be coerced, a blank required value, or a credential the acting
  # operator cannot see yields a per-key error and nothing is saved.
  class PluginConfigUpdater
    Result = Struct.new(:errors, :changed_keys, :audit_event, keyword_init: true) do
      def success? = errors.empty?
    end

    TRUE_VALUES = [ true, "true", "1", 1, "on" ].freeze
    FALSE_VALUES = [ false, "false", "0", 0, "off" ].freeze

    def initialize(manifest:, record:, params:, actor:, source:)
      @manifest = manifest
      @record = record
      @params = params.to_h.stringify_keys
      @actor = actor
      @source = source.to_s
    end

    def call
      errors = {}
      coerced = {}
      writable_entries.each do |entry|
        key = entry[:key].to_s
        unless @params.key?(key)
          # Omitted keys keep their stored value; a required one must already be set.
          errors[key] = "is required" if entry[:required] && effective_value(entry).nil?
          next
        end

        value, error = coerce(entry, @params[key])
        error ||= required_error(entry, value)
        error ||= credential_error(entry, value)
        if error
          errors[key] = error
        else
          coerced[key] = value
        end
      end
      return Result.new(errors: errors, changed_keys: []) if errors.any?

      persist(coerced)
    end

    private

    def writable_entries
      Array(@manifest&.config_schema).reject { |entry| entry[:type].to_s == "secret_env" }
    end

    def current_settings
      @current_settings ||= @record.config.to_h["settings"].to_h
    end

    def effective_value(entry)
      key = entry[:key].to_s
      current_settings.key?(key) ? current_settings[key] : entry[:default]
    end

    def coerce(entry, raw)
      case entry[:type].to_s
      when "integer" then coerce_integer(raw)
      when "boolean" then coerce_boolean(raw)
      else coerce_string(raw)
      end
    end

    def coerce_string(raw)
      return [ nil, "must be text" ] if raw.is_a?(Hash) || raw.is_a?(Array)

      text = raw.to_s.strip
      [ text.presence, nil ]
    end

    def coerce_integer(raw)
      return [ nil, nil ] if raw.nil? || raw.to_s.strip.empty?
      return [ raw, nil ] if raw.is_a?(Integer)

      [ Integer(raw.to_s.strip, 10), nil ]
    rescue ArgumentError, TypeError
      [ nil, "must be a whole number" ]
    end

    def coerce_boolean(raw)
      return [ true, nil ] if TRUE_VALUES.include?(raw)
      return [ false, nil ] if FALSE_VALUES.include?(raw)

      [ nil, "must be true or false" ]
    end

    def required_error(entry, value)
      return nil unless entry[:required]
      return nil unless value.nil?

      "is required"
    end

    # A value the operator is not changing is never re-validated, so a stored
    # credential that has since been revoked does not block unrelated edits.
    def credential_error(entry, value)
      return nil unless entry[:type].to_s == "credential"
      return nil if value.nil?
      return nil if value.to_s == effective_value(entry).to_s

      options = credential_options(entry)
      return nil if options.any? { |option| option[:id].to_s == value.to_s || option[:name].to_s == value.to_s }

      "is not an active credential you can use"
    end

    def credential_options(entry)
      Admin::PluginCredentialOptions.for(user: @actor, credential_type: entry[:credential_type])
    end

    def persist(coerced)
      old_values = {}
      new_values = {}
      coerced.each do |key, value|
        entry = writable_entries.find { |candidate| candidate[:key].to_s == key }
        previous = effective_value(entry)
        next if previous == value

        old_values[key] = previous
        new_values[key] = value
      end

      event = nil
      PluginRecord.transaction do
        @record.config = @record.config.to_h.merge("settings" => current_settings.merge(coerced))
        @record.save!
        if new_values.any?
          event = PluginConfigAuditEvent.create!(
            plugin_name: @record.name,
            actor_user_id: @actor&.id,
            actor_label: actor_label,
            source: @source,
            changed_keys: new_values.keys,
            old_values: old_values,
            new_values: new_values
          )
        end
      end
      Result.new(errors: {}, changed_keys: new_values.keys, audit_event: event)
    end

    def actor_label
      return nil if @actor.nil?

      @actor.try(:display_name).presence || @actor.try(:handle).presence || "user ##{@actor.id}"
    end
  end
end
