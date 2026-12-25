module Monitors
  module Investigations
    # Starts the investigation of an incident (DOC-49 section 10 step 4): one
    # investigation-only Job whose input is the whole failing run. It runs when
    # the monitor's alert policy says `investigate`, and an operator can start
    # one from the incident (the UI button and `monitor_investigate`).
    #
    # An incident is investigated at most once: the investigation record is
    # written first and the database refuses a second for the incident, so two
    # starts racing, or an operator starting one after the policy did, leave
    # exactly one. A failed investigation is never started again.
    class Starter
      def self.for_policy(incident)
        return unless incident.monitor.alert_policy == "investigate"

        StartInvestigationJob.perform_later(incident.id)
      end

      def initialize(agent_jobs: Syrus::Host::InvestigationJobCreator)
        @agent_jobs = agent_jobs
      end

      # The refusals that would stop a start, without starting anything.
      def check(incident)
        refusals = refusals_for(incident)
        refusals.empty? ? Result.ok(incident) : Result.refused(refusals)
      end

      # Starts the investigation. The value is the Investigation: running, or
      # failed (and escalated) when its Job could not be created.
      def call(incident, started_by:, actor: nil)
        investigation = record_start(incident, started_by: started_by, actor: actor)
        return Result.refused(investigation) unless investigation.is_a?(Investigation)

        Result.ok(launch(investigation))
      end

      private

      def refusals_for(incident)
        return [ Refusal.new(:incident_not_open, state: incident.state) ] unless incident.open?

        existing = Investigation.find_by(incident_id: incident.id)
        return [ Refusal.new(:investigation_exists, investigation_id: existing.id) ] if existing
        return [ Refusal.new(:target_repository_missing) ] unless repository_of(incident)&.user

        []
      end

      def repository_of(incident) = incident.monitor.target.repository

      # The investigation record claims the incident: anything that is not an
      # Investigation is the refusals.
      def record_start(incident, started_by:, actor:)
        incident.with_lock do
          refusals = refusals_for(incident)
          next refusals if refusals.any?

          Investigation.create!(incident: incident, started_by: started_by, started_by_user_id: actor&.id)
        end
      rescue ActiveRecord::RecordNotUnique
        [ Refusal.new(:investigation_exists, investigation_id: Investigation.find_by(incident_id: incident.id)&.id) ]
      end

      def launch(investigation)
        incident = investigation.incident
        repository = repository_of(incident)
        created = @agent_jobs.call(user: repository.user, repository: repository, prompt: Prompt.new(incident).to_s)
        return fail_to_start(investigation, "job_not_created") unless created.success?

        investigation.start_running!(created.job)
        investigation
      rescue StandardError => error
        Rails.logger.error("[Monitors::Investigations] incident #{investigation.incident_id}: #{error.class}: #{error.message}")
        fail_to_start(investigation, "job_not_created")
      end

      def fail_to_start(investigation, reason)
        Alerts.investigation_escalated(investigation) if investigation.record_failure!(reason)
        investigation
      end
    end
  end
end
