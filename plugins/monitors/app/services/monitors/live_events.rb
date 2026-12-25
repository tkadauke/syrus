module Monitors
  # Pushes run progress to the clients watching it. A run and each step result
  # are broadcast after they commit; the payload is the same structured value
  # the JSON API serves, so a client can replace what it has.
  module LiveEvents
    IN_FLIGHT_STREAM = "monitors:in_flight".freeze

    def self.run_stream(run_id) = "monitors:run:#{run_id}"

    # A run changed state, or recorded progress.
    def self.run_changed(run)
      broadcast(IN_FLIGHT_STREAM, type: "run", run: RunPayload.in_flight(run))
      broadcast(run_stream(run.id), type: "run", run: RunPayload.in_flight(run))
    end

    # A step result was recorded.
    def self.step_recorded(step_result)
      run = step_result.run
      payload = { type: "step", run_id: run.id, step: RunPayload.step_result(step_result) }
      broadcast(run_stream(run.id), payload)
      broadcast(IN_FLIGHT_STREAM, type: "run", run: RunPayload.in_flight(run)) if run.in_flight?
    end

    def self.broadcast(stream, payload)
      ActionCable.server.broadcast(stream, payload)
    rescue StandardError => error
      # Live updates are a convenience; a broken cable must never fail a run.
      Rails.logger.warn("[Monitors::LiveEvents] broadcast failed: #{error.class}")
    end
  end
end
