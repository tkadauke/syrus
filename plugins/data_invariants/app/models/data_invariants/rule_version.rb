module DataInvariants
  class RuleVersion < Syrus::Host::Record
    self.table_name = "data_invariants_rule_versions"

    belongs_to :rule, inverse_of: :versions, optional: false
    attribute :evaluation, :json, default: -> { {} }

    validates :number, numericality: { only_integer: true, greater_than: 0 }, uniqueness: { scope: :rule_id }
    validates :sql, presence: true
    validate :evaluation_shape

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

    def evaluation_shape
      return if evaluation.is_a?(Hash) && evaluation.keys.all? { |key| key.to_s == "identity_columns" } &&
        ColumnNames.valid?(evaluation.with_indifferent_access.fetch(:identity_columns, []))

      errors.add(:evaluation, :invalid)
    end
  end
end
