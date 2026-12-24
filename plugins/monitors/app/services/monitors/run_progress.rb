module Monitors
  # Where a run is: the step it is on, how long the run and that step have
  # taken, and how long each may take. Derived from the version's definition
  # and the step results recorded so far, never from messages.
  class RunProgress
    Current = Data.define(:step_id, :type, :phase, :position, :elapsed_ms, :deadline_ms)

    def initialize(run, now: Time.current)
      @run = run
      @now = now
      @definition = run.execution_version.definition
      @results = run.step_results.to_a
    end

    # Steps and teardown steps that still take part in the run (a disabled
    # step is recorded as skipped and is not waited on).
    def sequence
      @sequence ||= phase_steps("steps", @definition["steps"]) + phase_steps("teardown", @definition["teardown"])
    end

    def total_steps = sequence.size
    def completed_steps = sequence.count { |entry| result_for(entry) }

    # The sum of the deadlines of the steps that will run, or nil when none
    # names a deadline.
    def deadline_ms
      total = sequence.filter_map { |entry| step_deadline_ms(entry[:step]) }.sum
      total.positive? ? total : nil
    end

    def elapsed_ms
      return nil unless @run.started_at

      (((@run.finished_at || @now) - @run.started_at) * 1000).round
    end

    # The first step without a result, in running order. Nil before the run
    # starts and once every step has a result.
    def current
      return nil unless @run.state == "running"

      entry = sequence.find { |candidate| result_for(candidate).nil? }
      return nil unless entry

      Current.new(
        step_id: entry[:step]["id"], type: entry[:step]["type"], phase: entry[:phase], position: entry[:position],
        elapsed_ms: current_step_elapsed_ms, deadline_ms: step_deadline_ms(entry[:step])
      )
    end

    private

    def phase_steps(phase, steps)
      Array(steps).each_with_index.filter_map do |step, position|
        { step: step, phase: phase, position: position } if StepState.enabled?(step, now: @now)
      end
    end

    def result_for(entry)
      @results.find { |result| result.phase == entry[:phase] && result.step_id == entry[:step]["id"] }
    end

    def step_deadline_ms(step) = StepTypes.fetch(step["type"])&.deadline_ms(step["config"])

    # The newest result ends where the current step began; before any result
    # the step began when the run did.
    def current_step_elapsed_ms
      last = @results.max_by { |result| result.started_at.to_f + result.duration_ms / 1000.0 }
      began = last&.started_at ? last.started_at + (last.duration_ms / 1000.0) : @run.started_at
      began ? [ ((@now - began) * 1000).round, 0 ].max : nil
    end
  end
end
