module Coworkers
  class ReviewStep < Syrus::Host::AdversarialReviewStep
    MemoryPersistenceFailed = Syrus::Host::AdversarialReviewStep::MemoryPersistenceFailed
    def call
      raise Syrus::Host::ReviewerTargets::TargetRequired, "coworker_review requires a pinned reviewer target" if step.details.to_h["reviewer_target"].blank?
      super
    end
    private
    def review_step_kind = "coworker_review"
    def review_submit_tool = "submit_coworker_review"
    def review_event_kind = "coworker"
    def review_config = coworker_review_config
    def review_skip_label = "Coworker review"
    def review_iterations = Array(workflow.artifact("coworker_review_iterations"))
    def reviewer_prompt
      Coworkers::ReviewPrompt.new(issue: review_issue, diff: latest_agentic_diff, prior_findings: review_iterations,
        base_ref: review_base_ref, workflow_kind: workflow.trigger_kind, feedback_context: feedback_context_text,
        criteria: review_criteria, affected_projects: coworker_review_projects.to_a).to_s
    end

    # Plugin criteria describe shared records, so they are added only when the
    # pinned reviewer resolves; otherwise they would fall back to the owner's access.
    def review_criteria
      [ *coworker_review_projects.criteria, *(plugin_review_criteria if review_agent_grants.present?) ].uniq
    end

    # Plugins see the reviewing coworker's grants, not the Job owner's access.
    def review_agent_grants
      target = step.details.to_h["reviewer_target"]
      return {} if target.blank?

      @review_agent_grants ||= begin
        coworker = Syrus::Host::ReviewerTargets.resolve(
          target, owner: job.owner_user || job.user, repository: job.repository
        ).fetch(:record)
        Coworkers::RunContextContributor.review_prompt_grants(coworker, job)
      rescue Syrus::Host::ReviewerTargets::TargetUnavailable, ActiveRecord::RecordNotFound
        {}
      end
    end
    def coworker_review_projects
      @coworker_review_projects ||= Coworkers::ReviewProjects.call(
        workspace_path: workspace.path,
        changed_files: latest_agentic_changed_files
      )
    end
    def coworker_review_config
      Syrus::Host::SyrusYml.load_repo(workspace.path).plugin_configurations[Coworkers::ReviewPlan::KEY]
    rescue Syrus::Host::SyrusYml::ParseError, Errno::ENOENT
      nil
    end
  end
end
