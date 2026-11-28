module Coworkers
  class AutonomyInbox
    WINDOW = 24.hours

    def initialize(coworker:, user:)
      @coworker = coworker
      @user = user
    end

    def call
      events = Permissions::CoworkerAudit.events_for(coworker)
        .select { |event| event.action == "coworker_job_autonomy_action" }
        .last(100).reverse
      jobs = visible_jobs(events)
      {
        actions: events.map { |event| serialize(event, jobs[event.params["job_id"]]) },
        digest: digest(events.select { |event| event.performed_at >= WINDOW.ago }),
        autonomy_enabled: autonomy_enabled?
      }
    end

    private

    attr_reader :coworker, :user

    def visible_jobs(events)
      ids = events.filter_map { |event| event.params["job_id"] }
      Syrus::Host::Jobs.visible_to(user, scope: Syrus::Host::Jobs.where(id: ids)).index_by(&:id)
    end

    def serialize(event, job)
      params = event.params
      {
        id: event.id, action: params["autonomous_action"], occurred_at: event.performed_at.iso8601,
        rule_id: params["permission_rule_id"], evidence: params["evidence"] || {},
        guardrail_outcomes: params["guardrail_outcomes"] || {},
        job: job && { id: job.id, slug: job.slug, title: job.title, path: "/jobs/#{job.id}",
                      state: job.state, held: job.manual_paused? },
        hold_available: params["autonomous_action"] == "approve_job" && job&.open? && !job.manual_paused?
      }
    end

    def digest(events)
      events.group_by { |event| event.params["autonomous_action"] }.transform_values(&:count)
    end

    def autonomy_enabled?
      coworker.permission_rules.rules.where(policy: "allow").any? do |rule|
        Coworkers::JobAutonomy::CAPABILITIES.value?(rule.capability.to_s.sub(/@v\d+\z/, "")) &&
          rule.constraints.to_h["mode"] == "enabled"
      end
    end
  end
end
