module DataInvariants
  class Rule < Syrus::Host::Record
    self.table_name = "data_invariants_rules"

    belongs_to :target, inverse_of: :rules, optional: false
    has_many :view_grants, dependent: :delete_all
    has_many :checks, dependent: :restrict_with_error
    has_many :violations, dependent: :restrict_with_error
    has_many :versions, class_name: "DataInvariants::RuleVersion", inverse_of: :rule, dependent: :restrict_with_error

    VERSION_SETTINGS = %w[evidence_columns timeout_ms max_rows max_bytes].freeze

    attribute :evidence_columns, :json, default: -> { [] }

    SENSITIVE_COLUMNS = %w[job_settings].freeze
    include SensitiveWrites
    serialize :job_settings, coder: JSON
    encrypts :job_settings

    validates :name, presence: true, length: { maximum: 120 }, uniqueness: { scope: :target_id }
    validates :enabled, inclusion: { in: [ true, false ] }
    validates :severity, inclusion: { in: %w[info warning critical] }
    validates :interval_seconds, :timeout_ms, :max_rows, :max_bytes,
      numericality: { only_integer: true, greater_than: 0, less_than: 2**31 }
    validates :job_policy, inclusion: { in: %w[root_cause remediation] }, allow_nil: true
    validate do
      errors.add(:job_mode, :invalid) unless filing_policy.valid?
    end
    validate :published_settings, on: :update
    validate :evidence_allowlist
    validate :version_required, if: :enabled?

    validate :activation_required
    after_update :stop_checks, if: :saved_change_to_enabled?

    def connection_changed? = invalid_reason&.fetch("code", nil) == "connection_changed"

    def state
      return "invalid" if invalid_reason
      return "enabled" if enabled?

      active_version_id ? "disabled" : "draft"
    end

    def observability = enabled? ? "active" : "suspended"
    def filing_policy = JobPolicy.for(self)

    def automatic_job_candidate?
      enabled? && !invalid_reason && filing_policy.automatic? && filing_policy.valid?
    end

    def automatic_job_filing_eligible?
      automatic_job_candidate? && DataInvariants.enabled? && filing_policy.operator.present?
    end

    def active_version = active_version_id && versions.find_by(id: active_version_id)
    def current_version = versions.order(number: :desc).first

    private

    def activation_required
      return if validation_context == :activation
      return unless will_save_change_to_active_version_id? || (enabled? && will_save_change_to_enabled?)

      errors.add(:enabled, :invalid)
    end

    def stop_checks
      checks.disable_active!(code: invalid_reason ? "rule_invalid" : "rule_disabled") unless enabled?
    end

    def published_settings
      fields = VERSION_SETTINGS + [ "target_id" ]
      return unless fields.any? { |field| will_save_change_to_attribute?(field) }

      snapshot = (active_version || current_version)&.evaluation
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
