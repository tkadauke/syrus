module Monitors
  # Tells the Monitors UI that a run moved: it started, recorded a step result
  # or ended. The payload is the run's summary, so the in-flight view updates
  # without asking again. A broadcast failure never affects the run.
  module RunBroadcaster
    STREAM = "monitors:runs".freeze

    def self.broadcast(run)
      return if run.dry_run?

      ActionCable.server.broadcast(STREAM, { type: "run", run: RunSummary.call(run) })
    rescue StandardError => error
      Rails.logger.warn("monitors: run broadcast failed (#{error.class})")
      nil
    end
  end
end
