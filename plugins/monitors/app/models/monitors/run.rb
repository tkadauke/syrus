require "aasm"

module Monitors
  # One execution of a monitor version. A run is queued, then running, then in
  # exactly one terminal state. It never creates a Job, Workflow, Step or Run
  # of the core engine.
  class Run < Syrus::Host::Record
    include AASM

    self.table_name = "monitors_runs"

    TRIGGERS = %w[schedule deploy manual dry_run confirmation_repeat].freeze
    TERMINAL_STATES = %w[passed failed cancelled interrupted].freeze
    CANCELLATION_REASONS = %w[operator_request monitor_disabled monitor_changed superseded].freeze
    INTERRUPTION_REASONS = %w[worker_lost runner_exited runner_stalled no_capable_worker not_dispatched].freeze

    belongs_to :monitor, class_name: "Monitors::Monitor", inverse_of: :runs
    belongs_to :monitor_version, class_name: "Monitors::MonitorVersion"
    belongs_to :repeat_of_run, class_name: "Monitors::Run", optional: true
    has_many :step_results,
      -> { order(:position) },
      class_name: "Monitors::StepResult",
      foreign_key: :run_id,
      inverse_of: :run,
      dependent: :destroy

    attribute :required_capabilities, :json, default: -> { {} }

    validates :trigger, inclusion: { in: TRIGGERS }
    validates :cancellation_reason, inclusion: { in: CANCELLATION_REASONS }, allow_nil: true
    validates :interruption_reason, inclusion: { in: INTERRUPTION_REASONS }, allow_nil: true
    validates :repeat_of_run_id, presence: true, if: -> { trigger == "confirmation_repeat" }
    validate :version_belongs_to_monitor

    before_validation :track_in_flight

    scope :in_flight, -> { where(state: %w[queued running]) }
    scope :terminal, -> { where(state: TERMINAL_STATES) }
    # The only state that counts as a failure. An interrupted run is never one.
    scope :failures, -> { where(state: "failed") }

    aasm column: :state, whiny_transitions: false do
      state :queued, initial: true
      state :running
      state :passed
      state :failed
      state :cancelled
      state :interrupted

      event :begin_execution do
        transitions from: :queued, to: :running, after: :stamp_started
      end
      event :record_pass do
        transitions from: :running, to: :passed, guard: :no_failing_results?, after: :stamp_finished
      end
      event :record_failure do
        transitions from: :running, to: :failed, guard: :any_failing_result?, after: :stamp_finished
      end
      event :record_cancellation do
        transitions from: %i[queued running], to: :cancelled, after: :stamp_finished
      end
      event :record_interruption do
        transitions from: %i[queued running], to: :interrupted, after: :stamp_finished
      end
    end

    def terminal? = TERMINAL_STATES.include?(state)
    def in_flight? = !terminal?
    def counts_as_failure? = state == "failed"
    def dry_run? = trigger == "dry_run"

    # Teardown results never decide the run; only the steps do.
    def no_failing_results? = StepResult.where(run_id: id, phase: "steps").none?(&:failing?)
    def any_failing_result? = !no_failing_results?

    private

    def stamp_started
      self.started_at = Time.current
      self.last_heartbeat_at = started_at
    end

    def stamp_finished = self.finished_at = Time.current

    # In flight exactly while the run is not in a terminal state.
    def track_in_flight
      self.in_flight_monitor_id = terminal? ? nil : monitor_id
    end

    def version_belongs_to_monitor
      return if monitor_version.nil? || monitor_version.monitor_id == monitor_id

      errors.add(:monitor_version, :other_monitor)
    end
  end
end
