module DataInvariants
  class Check < Syrus::Host::Record
    self.table_name = "data_invariants_checks"

    belongs_to :target, optional: false
    belongs_to :rule, optional: false
    belongs_to :rule_version, optional: false

    scope :active, -> { where(state: %w[queued running cancelling]) }
    validates :trigger_kind, inclusion: { in: %w[scheduled manual] }
    validates :state, inclusion: { in: %w[queued running cancelling completed skipped failed cancelled disabled unavailable] }

    def outcome
      return "unknown" unless state == "completed" && started_at && finished_at && server_time &&
        observations&.fetch("available", false) && pages_completed.positive? && failure.nil?

      violation_count.zero? ? "passing" : "violations"
    end

    def stop!(status, code)
      with_lock do
        next if finished_at

        status = code = "cancelled" if state == "cancelling"
        self.observations = { available: false } if status == "unavailable" && observations.nil?
        update!(state: status, failure: { code: code }, finished_at: Time.current)
      end
      self
    end

    # A statement already in flight still consumes a target slot until the
    # driver closes its connection and the worker acknowledges cancellation.
    def cancel!
      with_lock do
        next if finished_at || state == "cancelling"

        started_at ? update!(state: "cancelling") : stop!("cancelled", "cancelled")
      end
      self
    end
  end
end
