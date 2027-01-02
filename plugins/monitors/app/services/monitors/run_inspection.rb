module Monitors
  # Everything the run inspector shows about one run: each step's typed
  # outcome with its fields (expected and actual values live there), its
  # timings and evidence, then the teardown results, and whether the run can
  # be run again.
  #
  # Text evidence is returned redacted as stored and capped; a screenshot (or
  # any binary artifact) is returned as a reference to the artifact endpoint.
  class RunInspection
    INLINE_TEXT_BYTES = 64 * 1024

    def initialize(run, now: Time.current)
      @run = run
      @now = now
    end

    def call
      {
        run: header,
        progress: RunSummary.call(@run, now: @now).slice(:elapsed_ms, :deadline_ms, :completed_steps, :total_steps, :current_step),
        steps: entries("steps", definition["steps"]),
        teardown: entries("teardown", definition["teardown"]),
        run_again: run_again
      }
    end

    private

    def definition = @run.execution_version.definition

    def header
      {
        id: @run.id,
        action_target: @run.monitor && ActionProvider.identity(@run.monitor),
        action_focus: @run.monitor && ActionProvider.run_choice(@run).except(:label),
        state: @run.state,
        trigger: @run.trigger,
        dry_run: @run.dry_run?,
        monitor: @run.monitor && { id: @run.monitor_id, name: @run.monitor.name },
        target: @run.execution_target && { id: @run.execution_target.id, name: @run.execution_target.name },
        version_number: @run.monitor_version&.number,
        repeat_of_run_id: @run.repeat_of_run_id,
        target_revision: @run.target_revision,
        deploys: @run.counts_as_failure? ? DeploysBetween.for_run(@run) : [],
        worker_hostname: @run.worker_hostname,
        interruption_reason: @run.interruption_reason,
        cancellation_reason: @run.cancellation_reason,
        queued_at: @run.queued_at&.iso8601,
        started_at: @run.started_at&.iso8601,
        finished_at: @run.finished_at&.iso8601,
        duration_ms: @run.started_at && @run.finished_at ? ((@run.finished_at - @run.started_at) * 1000).round : nil,
        teardown_failed: @run.teardown_failed?
      }
    end

    def results
      @results ||= @run.step_results.to_a
    end

    def artifacts_by_result
      @artifacts_by_result ||= begin
        columns = Artifact.column_names - %w[payload_blob]
        Artifact.where(step_result_id: results.map(&:id)).select(columns).order(:id).group_by(&:step_result_id)
      end
    end

    def entries(phase, steps)
      Array(steps).each_with_index.map do |step, position|
        result = results.find { |candidate| candidate.phase == phase && candidate.step_id == step["id"] }
        entry(step, phase, position, result)
      end
    end

    def entry(step, phase, position, result)
      {
        id: step["id"],
        type: step["type"],
        phase: phase,
        position: position,
        enabled: StepState.enabled?(step, now: @now),
        config: step["config"],
        assertions: Array(step["assertions"]),
        outcome: result&.outcome,
        fields: result&.fields,
        duration_ms: result&.duration_ms,
        started_at: result&.started_at&.iso8601,
        artifacts: Array(artifacts_by_result[result&.id]).map { |artifact| artifact_json(artifact) }
      }
    end

    def artifact_json(artifact)
      kind = ArtifactKinds.fetch(artifact.kind)
      json = {
        id: artifact.id, kind: artifact.kind, content_type: artifact.content_type, byte_size: artifact.byte_size,
        created_at: artifact.created_at&.iso8601, binary: kind&.binary || false
      }
      return json.merge(content: nil, truncated: false) if kind&.binary

      text = artifact.content.to_s
      json.merge(content: text.byteslice(0, INLINE_TEXT_BYTES).to_s.scrub, truncated: text.bytesize > INLINE_TEXT_BYTES)
    end

    # A run can be run again when it has a monitor and no run of that monitor
    # is in flight. A dry run belongs to no monitor, so it cannot.
    def run_again
      return { available: false, reason: "no_monitor", blocked_by_run_id: nil } if @run.monitor.nil?
      return { available: false, reason: "run_in_flight", blocked_by_run_id: in_the_way.id } if in_the_way

      { available: true, reason: nil, blocked_by_run_id: nil }
    end

    def in_the_way
      return @in_the_way if defined?(@in_the_way)

      @in_the_way = Run.in_flight.find_by(monitor_id: @run.monitor_id)
    end
  end
end
