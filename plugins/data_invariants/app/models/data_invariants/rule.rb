module DataInvariants
  class Rule < Syrus::Host::Record
    self.table_name = "data_invariants_rules"

    belongs_to :target, inverse_of: :rules, optional: false
    has_many :checks, dependent: :restrict_with_error
    has_many :violations, dependent: :restrict_with_error
    has_many :versions, class_name: "DataInvariants::RuleVersion", inverse_of: :rule, dependent: :restrict_with_error

    VERSION_SETTINGS = %w[evidence_columns timeout_ms max_rows max_bytes].freeze

    attribute :evidence_columns, :json, default: -> { [] }

    validates :name, presence: true, length: { maximum: 120 }, uniqueness: { scope: :target_id }
    validates :enabled, inclusion: { in: [ true, false ] }
    validates :severity, inclusion: { in: %w[info warning critical] }
    validates :interval_seconds, :timeout_ms, :max_rows, :max_bytes,
      numericality: { only_integer: true, greater_than: 0, less_than: 2**31 }
    validates :job_policy, inclusion: { in: %w[root_cause remediation] }, allow_nil: true
    validate :published_settings, on: :update
    validate :evidence_allowlist
    validate :version_required, if: :enabled?

    def current_version = versions.order(number: :desc).first

    private

    def published_settings
      fields = VERSION_SETTINGS + [ "target_id" ]
      return unless fields.any? { |field| will_save_change_to_attribute?(field) }

      snapshot = current_version&.evaluation
      return unless snapshot&.key?("identity_generation")

      fields.each { |field| errors.add(field, :invalid) unless self[field] == snapshot[field] }
    end

    def evidence_allowlist
      return if ColumnNames.valid?(evidence_columns)

      errors.add(:evidence_columns, :invalid)
    end

    def version_required
      errors.add(:enabled, :missing_version) unless versions.exists?
    end
  end
end
