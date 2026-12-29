module DataInvariants
  class RuleVersion < Syrus::Host::Record
    self.table_name = "data_invariants_rule_versions"

    SENSITIVE_COLUMNS = %w[sql evaluation].freeze
    include SensitiveWrites

    belongs_to :rule, inverse_of: :versions, optional: false
    attribute :evaluation, :json, default: -> { {} }

    validates :number, numericality: { only_integer: true, greater_than: 0 }, uniqueness: { scope: :rule_id }
    validates :sql, presence: true
    validate :evaluation_shape

    # Reading a snapshot never depends on its original contributor.
    def pack_available?
      id = evaluation.dig("pack", "id")
      !id || RulePack.available?(id)
    end

    def readonly? = persisted? || super

    # Both increment! and decrement! write counters without checking readonly?.
    def increment!(...)
      raise ActiveRecord::ReadOnlyRecord if readonly?

      super
    end

    # Active Record's delete bypasses the readonly check used by destroy.
    def delete
      raise ActiveRecord::ReadOnlyRecord if readonly?

      super
    end

    private

    # Existing rows may predate validation. New definitions must go through
    # RuleVersions so a raw association create cannot skip the sample.
    def evaluation_shape
      return if persisted?
      return if validation_context == :publication && Hash === evaluation &&
        ColumnNames.valid?(evaluation["identity_columns"]) && evaluation["identity_columns"].any? &&
        evaluation["identity_generation"].is_a?(Integer)

      errors.add(:evaluation, :invalid)
    end
  end
end
