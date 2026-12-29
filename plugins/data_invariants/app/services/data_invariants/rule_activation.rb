module DataInvariants
  class RuleActivation
    class Invalid < StandardError; end
    FAILURES = {
      invalid_schema: "schema_drift", invalid_output: "schema_drift", invalid_cursor: "schema_drift",
      invalid_sql: "invalid_query", invalid_definition: "invalid_query", rejected: "invalid_query",
      unstable_order: "invalid_query", missing_credentials: "missing_credentials"
    }.freeze

    def self.disable!(rule)
      rule.with_lock do
        raise Invalid unless rule.active_version_id

        rule.update!(enabled: false, invalid_reason: nil)
      end
    end

    def self.invalidate!(rule, version_id, code)
      rule.with_lock do
        next unless rule.enabled? && rule.active_version_id == version_id

        rule.update!(enabled: false, invalid_reason: { code: code, version_id: version_id })
      end
    end

    attr_reader :report

    def initialize(rule, context)
      @rule = Rule.find(rule.id)
      @context = context
    end

    def activate!(version_id:, operation:, from_check_id: nil)
      version = RuleVersion.find_by(rule_id: @rule.id, id: version_id) || raise(Invalid)
      raise Invalid unless [ @rule.current_version.id, @rule.active_version_id ].include?(version.id)
      raise Invalid if @rule.connection_changed?
      raise Invalid unless version.pack_available?
      @original = @rule.attributes
      target = @rule.target
      config = version.evaluation
      raise Invalid unless config["source_fingerprint"] && config["credential_id"] == target.read_credential_id &&
        config["target_id"] == target.id
      raise Invalid unless %w[resume rewind full_reset].include?(operation)
      reject!(version, :missing_credentials) unless target.credential_available?

      # Re-test the immutable candidate without holding a lock over remote I/O.
      database = target.database(context: @context)
      test = RuleTest.new(-> { false })
      @report = test.call(@rule, @context, RuleDefinition.published_options(version), saved_version: version)
      reject!(version, report[:status]) unless report[:status] == :ok
      source = test.source
      reject!(version, :invalid_schema) unless source.fingerprint == config["source_fingerprint"]
      reject!(version, :invalid_schema) if test.types && config["identity_types"] && test.types != config["identity_types"]

      @rule.with_lock do
        raise Invalid unless @rule.attributes == @original && Target.lock.find(target.id).attributes == target.attributes
        raise Invalid unless database.source_current?(source) && DataInvariants.enabled? && version.pack_available?
        raise Invalid unless [ @rule.current_version.id, @rule.active_version_id ].include?(version.id)

        publisher = ActionPolicy.execution_context(target, user_id: config["author_id"], chat_id: config["author_chat_id"],
          app: config["app_author"])
        raise Invalid unless publisher

        database.authorize_execution!(publisher)
        pending = cursor_decision(version, operation, from_check_id)
        @rule.checks.disable_active!(code: "version_activated")
        @rule.assign_attributes(config.slice(*Rule::VERSION_SETTINGS))
        @rule.assign_attributes(enabled: true, active_version_id: version.id, invalid_reason: nil, pending_cursor: pending)
        @rule.save!(context: :activation)
      end
    rescue ActiveRecord::RecordNotFound, Database::Rejected
      raise Invalid
    end

    def reset_cursor!(version_id:, operation:, from_check_id: nil)
      @rule.with_lock do
        version = @rule.active_version
        raise Invalid unless version && version.id == version_id && version.evaluation.dig("cursor", "strategy")
        raise Invalid unless %w[full_reset rewind].include?(operation) && !@rule.checks.active.exists?

        @rule.update!(pending_cursor: cursor_decision(version, operation, from_check_id))
      end
    end

    private

    def reject!(version, status)
      code = FAILURES[status]
      if code
        @rule.with_lock do
          # A failed candidate must never suspend another live definition.
          if (@rule.active_version_id || @rule.current_version.id) == version.id && @rule.attributes == @original
            @rule.update!(enabled: false, invalid_reason: { code: code, version_id: version.id })
          end
        end
      end
      raise Invalid
    end

    def cursor_decision(version, operation, from)
      cursor = version.evaluation["cursor"]
      raise Invalid if (operation == "rewind") != !from.nil?
      if operation == "full_reset"
        return { "operation" => operation } if cursor&.key?("strategy") && @rule.active_version_id
        return
      end

      previous = @rule.active_version || raise(Invalid)
      prior = previous.evaluation
      raise Invalid unless prior.values_at("source_fingerprint", "identity_generation") ==
        version.evaluation.values_at("source_fingerprint", "identity_generation")
      raise Invalid unless prior["cursor"] == cursor
      return if operation == "resume" && previous == version && !@rule.pending_cursor
      raise Invalid unless cursor&.key?("strategy")
      return @rule.pending_cursor if operation == "resume" && @rule.pending_cursor

      completed = @rule.checks.where(rule_version_id: previous.id, state: "completed").where.not(trigger_kind: "reconciliation")
      latest = completed.last
      origin = from ? completed.find_by(id: from) : latest
      raise Invalid if from && (!origin&.cursor_upper || !latest.cursor_upper || (origin.cursor_upper <=> latest.cursor_upper).positive?)

      { "operation" => operation, "from_check_id" => origin&.id, "previous_check_id" => latest&.id }
    end
  end
end
