module DataInvariants
  class Check < Syrus::Host::Record
    self.table_name = "data_invariants_checks"

    belongs_to :target, optional: false
    belongs_to :rule, optional: false
    belongs_to :rule_version, optional: false

    STOP_REQUESTS = {
      "cancelling" => [ "cancelled", "cancelled" ],
      "disabling" => [ "disabled", "plugin_disabled" ]
    }.freeze
    OCCUPIED = [ "running", *STOP_REQUESTS.keys ].freeze
    scope :active, -> { where(state: [ "queued", *OCCUPIED ]) }
    validates :trigger_kind, inclusion: { in: %w[scheduled manual] }
    validates :state, inclusion: { in: OCCUPIED + %w[queued completed skipped failed cancelled disabled unavailable] }

    def outcome
      return "unknown" unless state == "completed" && started_at && finished_at && server_time &&
        observations&.fetch("available", false) && pages_completed.positive? && failure.nil?

      violation_count.zero? ? "passing" : "violations"
    end

    def stop!(status, code)
      with_lock do
        next if finished_at

        status, code = STOP_REQUESTS.fetch(state) if stopping?
        self.observations = { available: false } if status == "unavailable" && observations.nil?
        update!(state: status, failure: { code: code }, finished_at: Time.current)
      end
      self
    end

    def stopping? = STOP_REQUESTS.key?(state)
    def acknowledge_stop! = stop!(*STOP_REQUESTS.fetch(state))
    def cancel! = request_stop!("cancelling")
    def disable! = request_stop!("disabling")

    private

    # The first request wins. Keep the slot until the driver closes and the
    # worker acknowledges the request, even if the plugin is enabled again.
    def request_stop!(request)
      with_lock do
        next if finished_at || stopping?

        started_at ? update!(state: request) : stop!(*STOP_REQUESTS.fetch(request))
      end
      self
    end
  end
end
