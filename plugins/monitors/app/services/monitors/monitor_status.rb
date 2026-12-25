module Monitors
  # What the monitors list shows for each monitor: its state, last run, 30-day
  # pass rate and the durations behind the sparkline. Every value is derived
  # from run records and their typed states; nothing reads a message.
  #
  # State, in order: disabled (the monitor is off), unknown (no run has ended
  # yet), failing (the latest ended run failed), flaky (the latest ended run
  # passed but one of the last RECENT_RUNS ended runs failed), passing.
  # Interrupted and cancelled runs are not evidence either way, so they are
  # never counted (Run#counts_as_failure?).
  class MonitorStatus
    STATES = %w[passing failing flaky disabled unknown].freeze
    WINDOW = 30.days
    RECENT_RUNS = 10
    SPARKLINE_POINTS = 30
    DECIDING_STATES = %w[passed failed].freeze

    Status = Data.define(:state, :last_run, :pass_rate, :runs_in_window, :durations_ms, :in_flight_run)

    # Statuses for the given monitors, by monitor id.
    def self.for(monitors, now: Time.current) = new(now: now).for(monitors)

    # Ids of the monitors currently in one of `states`.
    def self.ids_in_states(states, scope: Monitor.all, now: Time.current)
      wanted = Array(states).map(&:to_s)
      monitors = scope.to_a
      statuses = new(now: now).for(monitors)
      monitors.select { |monitor| wanted.include?(statuses.fetch(monitor.id).state) }.map(&:id)
    end

    def initialize(now: Time.current)
      @now = now
    end

    def for(monitors)
      monitors = monitors.to_a
      ids = monitors.map(&:id)
      return {} if ids.empty?

      rates = pass_counts(ids)
      latest = latest_runs(ids)
      in_flight = Run.in_flight.where(monitor_id: ids).index_by(&:monitor_id)
      monitors.index_with { |monitor| status_for(monitor, rates, latest, in_flight) }.transform_keys(&:id)
    end

    private

    def status_for(monitor, rates, latest, in_flight)
      ended = ended_runs(monitor.id)
      passed, failed = rates.fetch(monitor.id, [ 0, 0 ])
      Status.new(
        state: state_for(monitor, ended),
        last_run: latest[monitor.id],
        pass_rate: (passed.to_f / (passed + failed) if (passed + failed).positive?),
        runs_in_window: passed + failed,
        durations_ms: ended.first(SPARKLINE_POINTS).reverse.filter_map { |run| duration_ms(run) },
        in_flight_run: in_flight[monitor.id]
      )
    end

    def state_for(monitor, ended)
      return "disabled" unless monitor.enabled?(@now)
      return "unknown" if ended.empty?
      return "failing" if ended.first.counts_as_failure?

      ended.first(RECENT_RUNS).any?(&:counts_as_failure?) ? "flaky" : "passing"
    end

    # The monitor's most recent runs that passed or failed, newest first.
    def ended_runs(monitor_id)
      @ended ||= {}
      @ended[monitor_id] ||= Run.history.where(monitor_id: monitor_id, state: DECIDING_STATES)
        .order(id: :desc).limit([ RECENT_RUNS, SPARKLINE_POINTS ].max).to_a
    end

    # monitor id => [passed, failed] within the window.
    def pass_counts(ids)
      counts = Run.history.where(monitor_id: ids, state: DECIDING_STATES, created_at: (@now - WINDOW)..@now)
        .group(:monitor_id, :state).count
      ids.index_with { |id| [ counts.fetch([ id, "passed" ], 0), counts.fetch([ id, "failed" ], 0) ] }
    end

    def latest_runs(ids)
      latest_ids = Run.history.where(monitor_id: ids).group(:monitor_id).maximum(:id).values
      Run.where(id: latest_ids).index_by(&:monitor_id)
    end

    def duration_ms(run)
      return unless run.started_at && run.finished_at

      ((run.finished_at - run.started_at) * 1000).round
    end
  end
end
