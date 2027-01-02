module Monitors
  # The failures page: every open failure, acknowledged or not, and the most
  # recent closed ones, across all monitors. Each links to its runs. Every
  # field is a stored value; the status is derived from the failure's state
  # and whether it was acknowledged, never from a message.
  class FailureList
    CLOSED_LIMIT = 50

    def call
      open = Failure.opened.includes(:investigation, monitor: [ :target, :template ]).order(opened_at: :desc, id: :desc).to_a
      closed = Failure.closed.includes(:investigation, monitor: [ :target, :template ]).order(closed_at: :desc, id: :desc).limit(CLOSED_LIMIT).to_a
      {
        open: open.reject(&:acknowledged?).map { |failure| entry(failure) },
        acknowledged: open.select(&:acknowledged?).map { |failure| entry(failure) },
        closed: closed.map { |failure| entry(failure) },
        closed_limit: CLOSED_LIMIT
      }
    end

    def self.status(failure)
      return "closed" if failure.closed?

      failure.acknowledged? ? "acknowledged" : "open"
    end

    private

    def entry(failure)
      MonitorFailures.entry(failure).merge(
        status: self.class.status(failure),
        monitor: { id: failure.monitor_id, name: failure.monitor.name }
      )
    end
  end
end
