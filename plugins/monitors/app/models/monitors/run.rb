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
    # The states that say something about a monitor: only these reach
    # confirmation and incidents (Confirmation).
    DECIDED_STATES = %w[passed failed].freeze
    CONFIRMATION_STATES = %w[pending flake confirmed].freeze
    CANCELLATION_REASONS = %w[operator_request monitor_disabled monitor_changed superseded].freeze
    INTERRUPTION_REASONS = %w[worker_lost runner_exited runner_stalled cancel_requested no_capable_worker not_dispatched].freeze

    # A dry run belongs to no monitor and no version: it executes an unsaved
    # definition (`dry_run_definition`) against `target`.
    belongs_to :monitor, class_name: "Monitors::Monitor", inverse_of: :runs, optional: true
    belongs_to :monitor_version, class_name: "Monitors::MonitorVersion", optional: true
    belongs_to :target, class_name: "Monitors::Target", optional: true
    belongs_to :repeat_of_run, class_name: "Monitors::Run", optional: true
    has_many :step_results,
      -> { order(:position) },
      class_name: "Monitors::StepResult",
      foreign_key: :run_id,
      inverse_of: :run,
      dependent: :destroy

    attribute :required_capabilities, :json, default: -> { {} }
    attribute :dry_run_definition, :json

    validates :trigger, inclusion: { in: TRIGGERS }
    validates :cancellation_reason, inclusion: { in: CANCELLATION_REASONS }, allow_nil: true
    validates :interruption_reason, inclusion: { in: INTERRUPTION_REASONS }, allow_nil: true
    validates :confirmation_state, inclusion: { in: CONFIRMATION_STATES }, allow_nil: true
    validates :repeat_of_run_id, presence: true, if: -> { trigger == "confirmation_repeat" }
    validates :monitor, :monitor_version, presence: true, unless: :dry_run?
    validates :target, :dry_run_definition, :definition_digest, presence: true, if: :dry_run?
    validate :dry_run_has_no_monitor
    validate :version_belongs_to_monitor

    before_validation :track_in_flight
    # A new run is queued by column default, so it shows no state change.
    after_commit :broadcast_progress, if: -> { previously_new_record? || saved_change_to_state? }
    # A run that passed or failed is handed to confirmation, once it is committed.
    after_commit :record_confirmation, if: -> { saved_change_to_state? && DECIDED_STATES.include?(state) && !dry_run? }

    # A teardown that failed is alerted on, whatever the steps decided.
    after_commit :alert_teardown_failure, if: -> { saved_change_to_state? && TERMINAL_STATES.include?(state) && !dry_run? }

    scope :in_flight, -> { where(state: %w[queued running]) }
    scope :terminal, -> { where(state: TERMINAL_STATES) }
    # What history, pass rates and incidents read. A dry run is never in it.
    scope :history, -> { where.not(trigger: "dry_run") }
    scope :dry_runs, -> { where(trigger: "dry_run") }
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

    # The version the runner executes: the saved one, or for a dry run an
    # unsaved holder of the definition being tried.
    def execution_version
      dry_run? ? MonitorVersion.new(definition: dry_run_definition) : monitor_version
    end

    def execution_target = dry_run? ? target : monitor.target

    # Teardown results never decide the run; only the steps do.
    def no_failing_results? = StepResult.where(run_id: id, phase: "steps").none?(&:failing?)
    def any_failing_result? = !no_failing_results?

    # Teardown results that failed. They are recorded and alerted on but never
    # decide the run: only the steps phase does (no_failing_results?).
    def failing_teardown_results = step_results.where(phase: "teardown").select(&:failing?)
    def teardown_failed? = failing_teardown_results.any?

    private

    def broadcast_progress = RunBroadcaster.broadcast(self)

    def alert_teardown_failure
      Alerts.teardown_failed(self) if teardown_failed?
    rescue StandardError => error
      Rails.logger.error("[Monitors::Alerts] run #{id}: #{error.class}: #{error.message}")
    end

    # A failure here must not undo or fail the run that has already ended.
    def record_confirmation
      Confirmation.call(self)
    rescue StandardError => error
      Rails.logger.error("[Monitors::Confirmation] run #{id}: #{error.class}: #{error.message}")
    end

    def stamp_started
      self.started_at = Time.current
      self.last_heartbeat_at = started_at
    end

    def stamp_finished = self.finished_at = Time.current

    # In flight exactly while the run is not in a terminal state. A dry run has
    # no monitor, so it never takes a monitor's one slot.
    def track_in_flight
      self.in_flight_monitor_id = terminal? ? nil : monitor_id
    end

    def dry_run_has_no_monitor
      errors.add(:monitor, :present) if dry_run? && (monitor_id || monitor_version_id)
    end

    def version_belongs_to_monitor
      return if monitor_version.nil? || monitor_version.monitor_id == monitor_id

      errors.add(:monitor_version, :other_monitor)
    end
  end
end
