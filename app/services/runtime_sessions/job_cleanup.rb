require "securerandom"
require "timeout"

module RuntimeSessions
  # Stops only provider resources durably owned by one terminal Job. The chat
  # association is intentionally ignored: it is an observation/control link,
  # never an execution-ownership signal.
  class JobCleanup
    STOP_TIMEOUT = 30.seconds
    # Room after the provider stop for finalize to take the row lock. The
    # operation needs a deadline: Operation treats a blank one as elapsed, so a
    # startup's require_idle would begin over a cleanup still stopping.
    FINALIZE_MARGIN = 30.seconds
    LOG_LIMIT = RuntimeSessions::Operation::LOG_LIMIT
    ERROR_MAX_BYTES = 1_000

    class Failed < StandardError; end

    def initialize(job, trigger:)
      @job = job
      @trigger = trigger.to_s
    end

    def call
      failures = @job.runtime_sessions.order(:id).filter_map { |session| stop(session) }
      raise Failed, failures.join("; ").safe_byteslice(0, ERROR_MAX_BYTES) if failures.any?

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
        now = Time.current
        attempt = {
          "id" => operation_id,
          "job_id" => @job.id,
          "workflow_id" => session.workflow_id,
          "run_id" => session.run_id,
          "trigger" => @trigger,
          "started_at" => now.iso8601,
          "state" => session.stopped? ? "already_stopped" : "stopping"
        }
        attempts << attempt
        metadata["job_cleanup_attempts"] = attempts.last(LOG_LIMIT)
        metadata["runtime_operation"] = {
          "id" => operation_id, "kind" => "job_cleanup", "state" => "active",
          "started_at" => attempt.fetch("started_at"),
          "deadline_at" => (now + STOP_TIMEOUT + FINALIZE_MARGIN).iso8601, "job_id" => @job.id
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
      error_message = safe_error(error)
      finalize(session, operation_id, attempt, disposition: "stop_failed", error_message:) if attempt
      "Runtime Session #{session.id}: #{error_message}".safe_byteslice(0, ERROR_MAX_BYTES)
    end

    def finalize(session, operation_id, attempt, disposition:, error_message: nil)
      session.with_lock do
        session.reload(lock: true)
        return unless session.job_id == @job.id

        metadata = session.metadata.deep_dup
        attempts = Array(metadata["job_cleanup_attempts"])
        index = attempts.rindex { |entry| entry["id"] == operation_id }
        completed = attempt.merge(
          "state" => error_message ? "failed" : "completed",
          "completed_at" => Time.current.iso8601,
          "provider_resource_disposition" => disposition,
          "error" => error_message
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
          state: error_message ? "failed" : "stopped",
          last_error: error_message
        )
        RuntimeControlLease.revoke_for_stop!(runtime_session: session) unless error_message
      end
    end

    def safe_error(error)
      CommandRedactor.redact("#{error.class}: #{error.message}").safe_byteslice(0, ERROR_MAX_BYTES)
    end
  end
end
