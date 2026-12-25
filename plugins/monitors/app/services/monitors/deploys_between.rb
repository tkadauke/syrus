module Monitors
  # The deploys of a target that happened between the last pass of a monitor
  # and a failure: what changed in the app while the check was still passing.
  # Reads only recorded deploy events and run times.
  class DeploysBetween
    LIMIT = 20

    # The deploys before `run`: after the monitor's last pass before it, up to
    # the moment it ran. A monitor that never passed has no lower bound, so
    # the most recent LIMIT deploys are returned.
    def self.for_run(run)
      return [] unless run.monitor_id

      moment = run.started_at || run.queued_at
      last_pass = Run.history.where(monitor_id: run.monitor_id, state: "passed")
        .where(started_at: ...moment).order(started_at: :desc, id: :desc).first
      events(run.monitor.target_id, last_pass&.started_at, moment)
    end

    # The deploys that led to an incident: those before its first failing run.
    def self.for_incident(incident)
      for_run(incident.first_run)
    end

    def self.events(target_id, since, until_time)
      scope = DeployEvent.where(target_id: target_id).where(occurred_at: ..until_time)
      scope = scope.where("occurred_at > ?", since) if since
      scope.order(occurred_at: :desc, id: :desc).limit(LIMIT).reverse.map(&:to_entry)
    end
  end
end
