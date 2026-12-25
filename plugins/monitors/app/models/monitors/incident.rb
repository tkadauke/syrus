module Monitors
  # One ongoing problem of a monitor, identified by its fingerprint: the failing
  # step and the outcome code of a confirmed failure. A further confirmed
  # failure with the same fingerprint extends the open incident instead of
  # opening another, and the incident closes itself after two passing runs in a
  # row. The database refuses a second open incident for one fingerprint of a
  # monitor (open_fingerprint is set only while the incident is open).
  class Incident < Syrus::Host::Record
    self.table_name = "monitors_incidents"

    STATES = %w[open closed].freeze
    CLOSE_AFTER_PASSES = 2

    belongs_to :monitor, class_name: "Monitors::Monitor", inverse_of: :incidents
    belongs_to :first_run, class_name: "Monitors::Run"
    belongs_to :last_run, class_name: "Monitors::Run"
    has_one :investigation, class_name: "Monitors::Investigation", foreign_key: :incident_id, inverse_of: :incident, dependent: :destroy

    validates :state, inclusion: { in: STATES }
    validates :step_id, :outcome_code, :fingerprint, presence: true
    validates :failure_count, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
    validates :consecutive_passes, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

    before_validation :track_open_fingerprint
    # An incident opens on a confirmed failure only, so this is the one alert.
    # A failure to send never undoes the incident.
    after_create_commit :alert_opened
    # The alert policy decides whether the same failure is also investigated.
    after_create_commit :start_investigation

    scope :opened, -> { where(state: "open") }
    scope :closed, -> { where(state: "closed") }

    # The fingerprint of a failure: the failing step and its outcome code.
    def self.fingerprint_for(step_id, outcome_code) = "#{step_id}:#{outcome_code}"

    # The open incident of `monitor` with this fingerprint, if there is one.
    def self.open_with(monitor, fingerprint)
      opened.find_by(monitor_id: monitor.id, open_fingerprint: fingerprint)
    end

    # The first failed run of the confirmation that opened the incident:
    # `first_run` is the repeat that confirmed it, which repeats this run.
    def failing_root_run = first_run.repeat_of_run || first_run

    def open? = state == "open"
    def closed? = state == "closed"
    def acknowledged? = acknowledged_at.present?

    # A passing run in a row: one more pass, and the incident closes at the
    # second.
    def record_pass!(now: Time.current)
      return unless open?

      passes = consecutive_passes + 1
      if passes >= CLOSE_AFTER_PASSES
        update!(consecutive_passes: passes, state: "closed", closed_at: now)
      else
        update!(consecutive_passes: passes)
      end
    end

    # A failed run breaks the streak of passes.
    def record_failure!
      update!(consecutive_passes: 0) if open?
    end

    # A confirmed failure with this incident's fingerprint adds to it.
    def extend_with!(run, now: Time.current)
      update!(failure_count: failure_count + 1, last_run: run, last_failure_at: now, consecutive_passes: 0)
    end

    private

    def start_investigation
      Investigations::Starter.for_policy(self)
    rescue StandardError => error
      Rails.logger.error("[Monitors::Investigations] incident #{id}: #{error.class}: #{error.message}")
    end

    def alert_opened
      Alerts.incident_opened(self)
    rescue StandardError => error
      Rails.logger.error("[Monitors::Alerts] incident #{id}: #{error.class}: #{error.message}")
    end

    def track_open_fingerprint
      self.open_fingerprint = open? ? fingerprint : nil
    end
  end
end
