module Monitors
  # The JSON shapes the monitors views and the live channel share. Outcomes
  # and their fields are passed on as stored: the client renders them by
  # outcome name and never parses a message.
  module RunPayload
    # Longest artifact text sent inline; the full artifact stays stored.
    ARTIFACT_PREVIEW_BYTES = 64 * 1024

    module_function

    def timestamp(value) = value&.iso8601

    def duration_seconds(run)
      return unless run.started_at && run.finished_at

      (run.finished_at - run.started_at).round(1)
    end

    def run_summary(run)
      {
        id: run.id,
        state: run.state,
        trigger: run.trigger,
        queued_at: timestamp(run.queued_at),
        started_at: timestamp(run.started_at),
        finished_at: timestamp(run.finished_at),
        duration_seconds: duration_seconds(run),
        interruption_reason: run.interruption_reason,
        cancellation_reason: run.cancellation_reason
      }
    end

    # A run executing now, with the step it is on and the time left.
    def in_flight(run, now: Time.current)
      version = run.execution_version
      steps = enabled_steps(version.steps)
      recorded = run.step_results.select { |result| result.phase == "steps" }
      current = steps.find { |step| recorded.none? { |result| result.step_id == step["id"] } }
      running = run.state == "running"
      {
        **run_summary(run),
        monitor: run.monitor && { id: run.monitor.id, name: run.monitor.name },
        target: run.execution_target && { id: run.execution_target.id, name: run.execution_target.name },
        dry_run: run.dry_run?,
        version_number: run.monitor_version&.number,
        current_step: running && current ? { id: current["id"], type: current["type"], number: steps.index(current) + 1 } : nil,
        steps_total: steps.size,
        steps_done: recorded.size,
        deadline_seconds: (StepDeadline.for_steps(steps)&.fdiv(1000)),
        server_time: timestamp(now)
      }
    end

    def step_result(result, definition_step: nil)
      {
        step_id: result.step_id,
        phase: result.phase,
        position: result.position,
        type: definition_step && definition_step["type"],
        outcome: result.outcome,
        failing: result.failing?,
        fields: result.fields,
        duration_ms: result.duration_ms,
        started_at: timestamp(result.started_at),
        assertions: definition_step ? assertion_descriptions(definition_step) : [],
        artifacts: result.artifacts.map { |artifact| artifact_payload(artifact) }
      }
    end

    # Everything the run inspector shows.
    def detail(run, now: Time.current)
      version = run.execution_version
      results = run.step_results.includes(:artifacts).group_by { |result| [ result.phase, result.step_id ] }
      {
        **in_flight(run, now: now),
        required_capabilities: run.required_capabilities,
        worker_hostname: run.worker_hostname,
        target_revision: run.target_revision,
        repeat_of_run_id: run.repeat_of_run_id,
        can_run_again: !run.dry_run? && !run.monitor.nil?,
        steps: phase_steps(version.steps, "steps", results),
        teardown: phase_steps(version.teardown_steps, "teardown", results)
      }
    end

    def phase_steps(definition_steps, phase, results)
      definition_steps.each_with_index.map do |definition_step, index|
        result = results[[ phase, definition_step["id"] ]]&.first
        if result
          step_result(result, definition_step: definition_step)
        else
          {
            step_id: definition_step["id"], phase: phase, position: index, type: definition_step["type"], outcome: nil, failing: false,
            fields: {}, duration_ms: nil, started_at: nil, assertions: assertion_descriptions(definition_step), artifacts: []
          }
        end
      end
    end

    def enabled_steps(steps) = Array(steps).select { |step| step["enabled"] != false }

    def assertion_descriptions(step)
      Array(step["assertions"]).map { |assertion| { id: assertion["id"], type: assertion["type"] } }
    end

    def artifact_payload(artifact)
      kind = ArtifactKinds.fetch(artifact.kind)
      text = kind&.binary ? nil : artifact.content.to_s.byteslice(0, ARTIFACT_PREVIEW_BYTES).to_s.scrub
      {
        id: artifact.id,
        kind: artifact.kind,
        content_type: artifact.content_type,
        byte_size: artifact.byte_size,
        content: text,
        truncated: !kind&.binary && artifact.byte_size > ARTIFACT_PREVIEW_BYTES,
        content_path: kind&.binary ? "/api/v1/app/monitors/artifacts/#{artifact.id}/content" : nil
      }
    end
  end
end
