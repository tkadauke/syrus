module Monitors
  # What the monitors list shows for each monitor, derived from its runs: its
  # state, last run, 30-day pass rate and the durations behind the sparkline.
  #
  # The state is derived from structured run states only. Only runs that
  # passed or failed say anything about a monitor: a cancelled or interrupted
  # run is neither, so it never turns a monitor red (Run#counts_as_failure?).
  class MonitorSummaries
    STATES = %w[passing failing flaky disabled unknown].freeze
    # The newest finished runs a monitor's state is read from.
    STATE_WINDOW = 10
    # The newest finished runs the sparkline plots.
    SPARKLINE_RUNS = 30
    PASS_RATE_DAYS = 30
    # A monitor with a flake recorded this recently reads as flaky even when
    # its newest runs all passed (Confirmation records the flakes).
    FLAKY_WINDOW = 24.hours
    DECIDED_STATES = %w[passed failed].freeze

    Summary = Data.define(:state, :last_run, :pass_rate, :decided_runs, :durations_ms, :flake_count)

    # State of a monitor given its newest decided run states, newest first.
    def self.state_for(monitor, recent_states, now: Time.current)
      return "disabled" unless monitor.enabled?(now)
      return "unknown" if recent_states.empty?
      return "failing" if recent_states.first == "failed"

      return "flaky" if recent_states.first(STATE_WINDOW).include?("failed") || recently_flaked?(monitor, now)

      "passing"
    end

    def self.recently_flaked?(monitor, now)
      monitor.last_flake_at.present? && monitor.last_flake_at >= now - FLAKY_WINDOW
    end

    # The ids of the monitors in `scope` whose state is one of `states`.
    def self.ids_in_states(scope, states, now: Time.current)
      wanted = Array(states).map(&:to_s)
      new(scope.to_a, now: now).call.filter_map { |id, summary| id if wanted.include?(summary.state) }
    end

    def initialize(monitors, now: Time.current)
      @monitors = monitors.to_a
      @now = now
    end

    # monitor id => Summary
    def call
      return {} if @monitors.empty?

      recent = recent_decided_runs
      last_runs = last_run_by_monitor
      rates = pass_rates

      @monitors.to_h do |monitor|
        runs = recent.fetch(monitor.id, [])
        passed, failed = rates.fetch(monitor.id, [ 0, 0 ])
        [ monitor.id, Summary.new(
          state: self.class.state_for(monitor, runs.map(&:state), now: @now),
          last_run: last_runs[monitor.id],
          pass_rate: passed + failed > 0 ? (passed.fdiv(passed + failed)).round(4) : nil,
          decided_runs: passed + failed,
          durations_ms: runs.reverse.filter_map { |run| duration_ms(run) },
          flake_count: monitor.flake_count
        ) ]
      end
    end

    private

    def monitor_ids = @monitors.map(&:id)

    # monitor id => its newest SPARKLINE_RUNS passed or failed runs, newest
    # first. One query ranks them in the database instead of loading every run.
    def recent_decided_runs
      ranked = Run.where(monitor_id: monitor_ids, state: DECIDED_STATES)
        .select("monitors_runs.id, ROW_NUMBER() OVER (PARTITION BY monitors_runs.monitor_id ORDER BY monitors_runs.id DESC) AS rank_in_monitor")
      ids = Run.connection.select_values(
        "SELECT id FROM (#{ranked.to_sql}) ranked_runs WHERE rank_in_monitor <= #{SPARKLINE_RUNS.to_i}"
      )
      Run.where(id: ids).order(id: :desc).group_by(&:monitor_id)
    end

    def last_run_by_monitor
      ids = Run.history.where(monitor_id: monitor_ids).group(:monitor_id).maximum(:id).values
      Run.where(id: ids).index_by(&:monitor_id)
    end

    # monitor id => [passed, failed] over the pass-rate window.
    def pass_rates
      counts = Run.where(monitor_id: monitor_ids, state: DECIDED_STATES, finished_at: (@now - PASS_RATE_DAYS.days)..)
        .group(:monitor_id, :state).count
      monitor_ids.to_h { |id| [ id, [ counts.fetch([ id, "passed" ], 0), counts.fetch([ id, "failed" ], 0) ] ] }
    end

    def duration_ms(run)
      return nil unless run.started_at && run.finished_at

      ((run.finished_at - run.started_at) * 1000).round
    end
  end
end
