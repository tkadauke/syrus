module Monitors
  module Investigations
    # Starts the investigation of an incident: one investigation-only Job,
    # recorded as a MonitorInvestigation. An incident has at most one, ever: the
    # row is created under the incident's lock and the database refuses a second
    # one, so neither a policy start racing an operator's button nor a retried
    # callback can start another.
    #
    # An investigation that cannot start (the target links no repository, or the
    # Job cannot be created) is recorded as failed and handed to the operator
    # when the alert policy started it. It is never retried. A start an operator
    # asked for is refused with a typed reason instead, so they can fix the cause
    # and ask again.
    class Starter
      class JobNotCreated < StandardError; end

      def initialize(escalation: Escalation.new)
        @escalation = escalation
      end

      # The alert policy's start: every confirmed failure of a monitor that is
      # set to investigate.
      def start_by_policy(incident)
        return nil unless incident.monitor.alert_policy == "investigate"

        start(incident, started_by: "alert_policy")
      end

      # The value is the Investigation. A refusal is typed.
      def start(incident, started_by:)
        incident.with_lock do
          next Result.refused(Refusal.new(:incident_not_open, state: incident.state)) unless incident.open?

          existing = Investigation.find_by(incident_id: incident.id)
          next Result.refused(Refusal.new(:investigation_already_started, investigation_id: existing.id)) if existing

          repository = incident.monitor.target.repository
          if repository.nil?
            next Result.refused(Refusal.new(:target_repository_unlinked, target_id: incident.monitor.target_id)) if started_by == "operator"

            next Result.ok(record_failure(incident, started_by, "repository_unlinked"))
          end

          create(incident, repository, started_by)
        end
      rescue ActiveRecord::RecordNotUnique
        existing = Investigation.find_by(incident_id: incident.id)
        Result.refused(Refusal.new(:investigation_already_started, investigation_id: existing&.id.to_s))
      end

      private

      def create(incident, repository, started_by)
        investigation = nil
        Incident.transaction(requires_new: true) do
          investigation = Investigation.create!(incident: incident, started_by: started_by)
          job = create_job(incident, repository)
          investigation.update!(job: job)
        end
        Result.ok(investigation)
      rescue JobNotCreated, ActiveRecord::RecordInvalid
        started_by == "operator" ? Result.refused(Refusal.new(:investigation_job_not_created)) : Result.ok(record_failure(incident, started_by, "job_not_created"))
      end

      def create_job(incident, repository)
        owner = repository.user
        raise JobNotCreated unless owner

        result = Syrus::Host::InvestigationJobCreator.call(user: owner, repository: repository, prompt: Prompt.new(incident).to_s)
        raise JobNotCreated unless result.success?

        result.job
      end

      def record_failure(incident, started_by, code)
        investigation = Investigation.create!(incident: incident, started_by: started_by, state: "failed", failure_code: code)
        @escalation.call(investigation, "failed")
        investigation
      end
    end
  end
end
