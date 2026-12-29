module DataInvariants
  # One episode per row. Resolution releases the slot but keeps the complete
  # history, including any decision to tolerate the data during that episode.
  class Violation < Syrus::Host::Record
    self.table_name = "data_invariants_violations"

    belongs_to :rule, optional: false
    belongs_to :target, optional: false
    has_many :job_links, dependent: :restrict_with_error
    has_many :occurrences, dependent: :restrict_with_error
    encrypts :identity_values
    attr_readonly :fingerprint, :rule_id, :target_id, :identity_generation, :identity_values, :first_detected_at

    scope :unresolved, -> { where(open_slot: 1) }
    DECISIONS = %w[acknowledged waived accepted_legacy prevention_claimed].freeze
    validates :disposition, inclusion: { in: DECISIONS }, allow_nil: true
    validates :disposition_reason, :disposition_at, presence: true, if: :disposition?
    validates :resolution_reason, presence: true, if: :resolved_at?
    validates :disposition_reason, :resolution_reason, length: { maximum: 4096 }

    def waive!(reason:)
      tolerate!("waived", reason)
    end

    def accept_legacy!(reason:)
      tolerate!("accepted_legacy", reason)
    end

    def resolve!(reason:)
      with_lock do
        raise ActiveRecord::ReadOnlyRecord if resolved_at?

        update!(resolved_at: Time.current, resolution_reason: reason, open_slot: nil)
      end
    end

    def tolerate!(decision, reason)
      with_lock do
        raise ActiveRecord::ReadOnlyRecord if resolved_at? || disposition?

        update!(disposition: decision, disposition_reason: reason, disposition_at: Time.current)
      end
    end
  end
end
