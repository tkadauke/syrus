module DataInvariants
  class JobLink < Syrus::Host::Record
    self.table_name = "data_invariants_job_links"

    SENSITIVE_COLUMNS = %w[instructions].freeze
    include SensitiveWrites
    serialize :instructions, coder: JSON
    encrypts :instructions

    belongs_to :violation, optional: false
    validates :job_id, numericality: { only_integer: true, greater_than: 0 }
    validate do
      errors.add(:instructions, :invalid) if new_record? && (validation_context != :link || instructions.blank?)
    end

    def readonly? = persisted? || super

    # Render once under the rule lock so every link in a group keeps the
    # same instructions even if the policy or observed rows change later.
    def self.record!(rule:, job_id:, violation_ids:)
      rule.with_lock do
        policy = rule.filing_policy
        operator = policy.operator
        raise ActiveRecord::RecordNotFound unless operator && (!policy.automatic? || rule.automatic_job_filing_eligible?)

        settings = rule.job_settings
        Syrus::Host::Jobs.visible_to(operator).where(repository_id: settings.fetch("repository_id")).find(job_id)
        snapshot, locked = JobInstructions.new(rule).render(violation_ids)
        snapshot.fetch("violations").map do |row|
          link = new(job_id: job_id, violation: locked.fetch(row.fetch("id")), instructions: snapshot)
          link.save!(context: :link)
          link
        end
      end
    end
  end
end
