module Monitors
  # A monitor's run history: a timeline of runs classified by how they ended,
  # and the duration of each step over those runs.
  #
  # The classification reads structure only. A failed run is a flake when its
  # confirmation repeat passed; every other terminal state is its own kind, so
  # a cancelled or interrupted run is never counted as a failure.
  class RunHistory
    DEFAULT_LIMIT = 50
    MAX_LIMIT = 200
    KINDS = %w[passed flaked failed cancelled interrupted queued running].freeze

    def initialize(monitor, limit: DEFAULT_LIMIT, before_id: nil)
      @monitor = monitor
      @limit = limit.to_i.clamp(1, MAX_LIMIT)
      @before_id = before_id.presence&.to_i
    end

    def call
      {
        runs: entries,
        step_durations: step_durations,
        next_before_id: next_before_id,
        limit: @limit
      }
    end

    private

    def page
      @page ||= begin
        scope = Run.history.where(monitor_id: @monitor.id).includes(:monitor_version).order(id: :desc)
        scope = scope.where(id: ...@before_id) if @before_id
        scope.limit(@limit + 1).to_a
      end
    end

    def runs = page.first(@limit)

    def next_before_id = page.size > @limit ? runs.last.id : nil

    def results_by_run
      @results_by_run ||= StepResult.where(run_id: runs.map(&:id), phase: "steps").order(:position).group_by(&:run_id)
    end

    # run id => true for failed runs whose confirmation repeat passed.
    def flaked_ids
      @flaked_ids ||= begin
        failed = runs.select(&:counts_as_failure?).map(&:id)
        Run.where(repeat_of_run_id: failed, trigger: "confirmation_repeat", state: "passed").distinct.pluck(:repeat_of_run_id).to_set
      end
    end

    def kind(run)
      return "flaked" if run.counts_as_failure? && flaked_ids.include?(run.id)

      run.state == "failed" ? "failed" : run.state
    end

    def entries
      runs.map do |run|
        failing = Array(results_by_run[run.id]).find(&:failing?)
        {
          id: run.id,
          kind: kind(run),
          state: run.state,
          trigger: run.trigger,
          version_number: run.monitor_version&.number,
          target_revision: run.target_revision,
          started_at: run.started_at&.iso8601,
          finished_at: run.finished_at&.iso8601,
          duration_ms: run.started_at && run.finished_at ? ((run.finished_at - run.started_at) * 1000).round : nil,
          failed_step_id: failing&.step_id,
          failed_outcome: failing&.outcome
        }
      end
    end

    # One series per step id, oldest run first. A skipped step took no time
    # worth plotting, so it contributes no point.
    def step_durations
      series = Hash.new { |hash, key| hash[key] = [] }
      runs.reverse_each do |run|
        Array(results_by_run[run.id]).each do |result|
          next if result.outcome == "skipped"

          series[result.step_id] << { run_id: run.id, at: (result.started_at || run.started_at)&.iso8601, duration_ms: result.duration_ms, outcome: result.outcome }
        end
      end
      series.map { |step_id, points| { step_id: step_id, points: points } }
    end
  end
end
