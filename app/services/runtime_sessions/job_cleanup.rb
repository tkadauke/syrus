require "securerandom"
require "timeout"

module RuntimeSessions
  # Stops only provider resources durably owned by one terminal Job. The chat
  # association is intentionally ignored: it is an observation/control link,
  # never an execution-ownership signal.
  class JobCleanup
    STOP_TIMEOUT = 30.seconds
    LOG_LIMIT = RuntimeSessions::Operation::LOG_LIMIT

    class Failed < StandardError; end

    def initialize(job, trigger:)
      @job = job
      @trigger = trigger.to_s
    end

    def call
      failures = @job.runtime_sessions.order(:id).filter_map { |session| stop(session) }
      raise Failed, failures.join("; ") if failures.any?

      true
    end

    private

    def stop(session)
      operation_id = SecureRandom.uuid
      attempt = nil
      should_stop = false

      session.with_lock do
        session.reload(lock: true)
        return unless session.job_id == @job.id

        metadata = session.metadata.deep_dup
        attempts = Array(metadata["job_cleanup_attempts"])
        attempt = {
          "id" => operation_id,
          "job_id" => @job.id,
          "workflow_id" => session.workflow_id,
          "run_id" => session.run_id,
          "trigger" => @trigger,
          "started_at" => Time.current.iso8601,
          "state" => session.stopped? ? "already_stopped" : "stopping"
        }
        attempts << attempt
        metadata["job_cleanup_attempts"] = attempts.last(LOG_LIMIT)
        metadata["runtime_operation"] = {
          "id" => operation_id, "kind" => "job_cleanup", "state" => "active",
          "started_at" => attempt.fetch("started_at"), "job_id" => @job.id
        }
        session.update!(metadata: metadata, state: "stopping") unless session.stopped?
        session.update!(metadata: metadata) if session.stopped?
        should_stop = !session.stopped?
      end

      unless should_stop
        finalize(session, operation_id, attempt, disposition: "already_stopped")
        return nil
      end

      Timeout.timeout(STOP_TIMEOUT) do
        RuntimeSessionProviders.for(session.provider_key).new.stop_session(session.id)
      end
      finalize(session, operation_id, attempt, disposition: "stopped")
      nil
    rescue StandardError => error
      finalize(session, operation_id, attempt, disposition: "stop_failed", error: error) if attempt
      "Runtime Session #{session.id}: #{error.class}: #{error.message}"
    end

    def finalize(session, operation_id, attempt, disposition:, error: nil)
      session.with_lock do
        session.reload(lock: true)
        return unless session.job_id == @job.id

        metadata = session.metadata.deep_dup
        attempts = Array(metadata["job_cleanup_attempts"])
        index = attempts.rindex { |entry| entry["id"] == operation_id }
        completed = attempt.merge(
          "state" => error ? "failed" : "completed",
          "completed_at" => Time.current.iso8601,
          "provider_resource_disposition" => disposition,
          "error" => error && "#{error.class}: #{error.message}"
        ).compact
        attempts[index] = completed if index
        metadata["job_cleanup_attempts"] = attempts.last(LOG_LIMIT)
        metadata["runtime_operation"] = {
          "id" => operation_id, "kind" => "job_cleanup", "state" => "completed",
          "completed_at" => completed.fetch("completed_at"), "outcome" => disposition,
          "job_id" => @job.id, "error" => completed["error"]
        }.compact
        session.update!(
          metadata: metadata,
          state: error ? "failed" : "stopped",
          last_error: error && "#{error.class}: #{error.message}"
        )
      end
    end
  end
end
