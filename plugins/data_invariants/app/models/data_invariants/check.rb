module DataInvariants
  class Check < Syrus::Host::Record
    self.table_name = "data_invariants_checks"

    SENSITIVE_COLUMNS = %w[cursor_lower cursor_upper page_checkpoint].freeze
    include SensitiveWrites

    belongs_to :target, optional: false
    belongs_to :rule, optional: false
    belongs_to :rule_version, optional: false
    has_many :occurrences, dependent: :restrict_with_error

    STOP_REQUESTS = {
      "cancelling" => [ "cancelled", "cancelled" ],
      "disabling" => [ "disabled", "plugin_disabled" ]
    }.freeze
    OCCUPIED = [ "running", *STOP_REQUESTS.keys ].freeze
    scope :active, -> { where(state: [ "queued", *OCCUPIED ]) }
    validates :trigger_kind, inclusion: { in: %w[scheduled manual reconciliation] }
    validates :state, inclusion: { in: OCCUPIED + %w[queued completed skipped failed cancelled disabled unavailable] }

    # Match queued rows first so a concurrent claim either loses to the
    # first update or becomes visible to the second. Preserve prior stops.
    def self.disable_active!(code: "plugin_disabled")
      now = Time.current
      status = STOP_REQUESTS.fetch("disabling").first
      where(state: "queued").update_all(state: status, failure: { code: code }, finished_at: now, updated_at: now)
      where(state: "running").update_all(state: "disabling", failure: { code: code }, updated_at: now)
    end

    def reconciliation? = trigger_kind == "reconciliation"

    def outcome
      return "unknown" unless state == "completed" && started_at && finished_at && server_time &&
        observations&.fetch("available", false) && pages_completed.positive? && failure.nil?

      violation_count.zero? ? "passing" : "violations"
    end

    # Fence a worker that returns after the scheduler recovered its slot.
    def start!
      now = Time.current
      update!(state: "running", started_at: now, first_started_at: first_started_at || now, failure: nil)
      @claimed_at = started_at
    end

    def current_attempt? = !@claimed_at || @claimed_at == started_at
    def running_attempt? = current_attempt? && state == "running"

    def stop!(status, code)
      with_lock do
        next if finished_at || !current_attempt?

        if stopping?
          status, requested_code = STOP_REQUESTS.fetch(state)
          code = failure&.fetch("code", nil) || requested_code
        end
        self.observations = { available: false } if status == "unavailable" && observations.nil?
        update!(state: status, failure: { code: code }, finished_at: Time.current)
      end
      self
    end

    def stopping? = STOP_REQUESTS.key?(state)
    def acknowledge_stop! = stop!(*STOP_REQUESTS.fetch(state))

    # The first request wins. Keep the slot until the driver closes and the
    # worker acknowledges the request, even if the plugin is enabled again.
    def cancel!
      with_lock do
        next if finished_at || stopping?

        started_at ? update!(state: "cancelling") : stop!(*STOP_REQUESTS.fetch("cancelling"))
      end
      self
    end
  end
end
