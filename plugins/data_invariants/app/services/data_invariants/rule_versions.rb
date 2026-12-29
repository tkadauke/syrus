module DataInvariants
  class RuleVersions
    IDENTITY_FIELDS = %w[identity_columns discriminator_column adapter target_id credential_id].freeze

    class Stale < StandardError; end
    class ResetRequired < StandardError; end

    def self.publish!(confirm_same_identity: false, **options)
      new(**options).append!(reset: false, confirm_same_identity: confirm_same_identity)
    end

    def self.reset_identity!(**options)
      new(**options).append!(reset: true)
    end

    # Pass zero for a new rule, otherwise the number the editor started from.
    def initialize(rule:, context:, expected_number:, settings: {}, **query)
      @rule = rule.new_record? ? rule.dup : Rule.find(rule.id)
      @context = context
      @expected = expected_number
      @original = @rule.attributes
      @target = @rule.target.attributes
      # Further edits inherit the staged settings while checks keep using the active version.
      if @rule.active_version_id
        @rule.assign_attributes(@rule.current_version.evaluation.slice(*Rule::VERSION_SETTINGS))
      end
      @definition = RuleDefinition.draft(@rule, settings: settings, **query)
    end

    def append!(reset:, confirm_same_identity: false)
      prepare!(reset: reset, confirm_same_identity: confirm_same_identity).call
    end

    # A pack samples all its candidates before opening one write transaction.
    def prepare!(reset:, confirm_same_identity: false, pack: nil)
      previous = check_current!(@rule)
      reset = true if @rule.connection_changed?
      evaluation = @definition.evaluation
      prior = previous&.evaluation
      query_changed = previous && (previous.sql != @definition.sql || prior["parameters"] != evaluation["parameters"])
      if reset
        raise ResetRequired unless previous
      elsif query_changed && !confirm_same_identity.equal?(true)
        raise ResetRequired
      elsif previous && prior.values_at(*IDENTITY_FIELDS) != evaluation.values_at(*IDENTITY_FIELDS)
        raise ResetRequired
      end

      # Do not hold a host database lock during remote I/O.
      database = @rule.target.database(context: @context)
      types, source = RuleSample.verify!(@definition, database)
      number = @expected + 1
      generation = number
      if previous && !reset
        raise ResetRequired unless prior["source_fingerprint"] == source.fingerprint

        old_types = prior["identity_types"]
        raise ResetRequired if old_types && types && old_types != types
        types ||= old_types
        generation = prior.fetch("identity_generation")
      end
      snapshot = evaluation.merge("identity_generation" => generation, "identity_types" => types,
        "source_fingerprint" => source.fingerprint, "identity_confirmed" => !!query_changed && !reset,
        "identity_reset" => reset, "author_id" => @context.user.id)
      snapshot["app_author"] = true if @context.surface == :api
      snapshot["author_chat_id"] = @context.chat_session.id if @context.chat?
      snapshot["pack"] = pack if pack
      -> { persist!(database, source, number, snapshot) }
    rescue Database::SourceChanged
      raise Stale
    end

    private

    def persist!(database, source, number, snapshot)
      Rule.transaction do
        locked = @rule.new_record? ? @rule : Rule.lock.find(@rule.id)
        raise Stale unless locked.new_record? || locked.attributes == @original
        raise Stale unless Target.lock.find(locked.target_id).attributes == @target
        check_current!(locked)
        raise Stale unless database.source_current?(source)
        locked.save! if locked.new_record?
        version = locked.versions.build(number: number, sql: @definition.sql, evaluation: snapshot)
        version.save!(context: :publication)
        locked.invalid_reason = nil if locked.connection_changed?
        locked.update!(@rule.attributes.slice(*Rule::VERSION_SETTINGS)) unless locked.active_version_id
        version
      end
    end

    def check_current!(rule)
      previous = rule.current_version
      raise Stale unless Integer === @expected && (previous&.number || 0) == @expected
      previous
    end
  end
end
