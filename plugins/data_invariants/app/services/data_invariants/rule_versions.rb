module DataInvariants
  class RuleVersions
    IDENTITY_FIELDS = %w[identity_columns adapter target_id credential_id].freeze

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
      @rule = Rule.find(rule.id)
      @context = context
      @expected = expected_number
      @original = @rule.attributes
      @target = @rule.target.attributes
      raise RuleDefinition::Invalid unless Hash === settings && settings.keys.map(&:to_s).uniq.size == settings.size
      settings.each do |key, value|
        raise RuleDefinition::Invalid unless Rule::VERSION_SETTINGS.include?(key.to_s)
        raise RuleDefinition::Invalid unless key.to_s == "evidence_columns" || Integer === value
      end

      @rule.assign_attributes(settings.deep_dup)
      @definition = RuleDefinition.new(@rule, **query)
    end

    def append!(reset:, confirm_same_identity: false)
      previous = check_current!(@rule)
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
      Rule.transaction do
        locked = Rule.lock.find(@rule.id)
        raise Stale unless locked.attributes == @original && Target.lock.find(locked.target_id).attributes == @target
        check_current!(locked)
        raise Stale unless database.source_current?(source)
        version = locked.versions.build(number: number, sql: @definition.sql, evaluation: snapshot)
        version.save!(context: :publication)
        locked.update!(@rule.attributes.slice(*Rule::VERSION_SETTINGS))
        version
      end
    end

    private

    def check_current!(rule)
      previous = rule.current_version
      raise Stale unless Integer === @expected && (previous&.number || 0) == @expected
      previous
    end
  end
end
