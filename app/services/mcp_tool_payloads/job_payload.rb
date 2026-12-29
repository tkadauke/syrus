module McpToolPayloads
  # Shared job payload builders used by chat MCP read tools and future insight jobs.
  # Extend this module into a class's singleton to get all helpers as class methods.
  module JobPayload
    # Full job detail payload for read_job — includes dependencies and split PR numbers.
    def job_detail_payload(job, deployment_stages_plan: nil, include_state_transitions: false)
      payload = {
        id: job.id,
        repository_slug: job.repository&.slug,
        kind: job.kind,
        issue_number: job.issue_number,
        pr_number: job.pr_number || job.external_pr_number,
        internal_pr_number: job.pr_number,
        external_pr_number: job.external_pr_number,
        branch_name: job.branch_name,
        **job_state_payload(job),
        closure_reason: job.closure_reason,
        canonical_job_id: job.canonical_job_id,
        agent_provider: job.workflow_agent_provider,
        job_provider_setting: job.job_provider_setting,
        planned_execution: job.planned_execution_json,
        priority: job.priority,
        issue_title: job.issue_title,
        goal_provenance: App::GoalProvenancePayload.for(job),
        scheduled_task_id: job.scheduled_task_id,
        landed_sha: job.landed_sha,
        commits_behind_base: job.commits_behind_base,
        dependencies: job.dependencies.order(:id).filter_map { |dep| dependency_payload(dep) },
        created_at: job.created_at&.iso8601,
        updated_at: job.updated_at&.iso8601
      }.merge(pending_chat_feedback_payload(job))
       .merge(deployment_stages_payload(job, plan: deployment_stages_plan))
       .merge(approval_evidence_payload(job))
       .merge(invalidation_evidence_payload(job))
       .merge(landing_blocker_override_payload(job))
      return payload unless include_state_transitions

      payload.merge(state_transition_history_payload(job))
    end

    def pending_chat_feedback_payload(job)
      feedback = job.job_chat_feedbacks.pending.oldest_first.map do |record|
        {
          id: record.id,
          feedback: record.feedback,
          workflow_id: record.workflow_id,
          created_at: record.created_at&.iso8601
        }
      end
      feedback.any? ? { pending_chat_feedback: feedback } : {}
    end

    # Compact payload for list_jobs — includes repository_slug but not dependencies.
    def job_list_payload(job)
      {
        id: job.id,
        repository_slug: job.repository&.slug,
        kind: job.kind,
        issue_number: job.issue_number,
        pr_number: job.pr_number || job.external_pr_number,
        branch_name: job.branch_name,
        **job_state_payload(job),
        closure_reason: job.closure_reason,
        agent_provider: job.workflow_agent_provider,
        job_provider_setting: job.job_provider_setting,
        priority: job.priority,
        issue_title: job.issue_title,
        goal_provenance: App::GoalProvenancePayload.for(job),
        created_at: job.created_at&.iso8601,
        updated_at: job.updated_at&.iso8601
      }
    end

    def job_state_payload(job, workflow: job.latest_workflow, cannot_proceed: nil)
      blocked = job.needs_attention_reason == "agent_cannot_proceed" && (workflow&.state || job[:latest_workflow_state]) == "blocked"
      cannot_proceed ||= workflow&.artifact("cannot_proceed") if blocked
      unless blocked && cannot_proceed.is_a?(Hash)
        return { state: job.state, work_status: App::WorkStatus.job(job, workflow: workflow) }
      end

      {
        state: "blocked",
        underlying_state: job.state,
        needs_attention: true,
        state_label: "blocked: agent cannot proceed",
        needs_attention_reason: job.needs_attention_reason,
        cannot_proceed_reason: cannot_proceed["reason"]
      }
    end

    # Minimal payload for search_jobs results — title-focused.
    def job_search_payload(job, cannot_proceed:)
      {
        id: job.id,
        repository_slug: job.repository&.slug,
        kind: job.kind,
        issue_title: job.issue_title,
        **job_state_payload(job, workflow: nil, cannot_proceed:).slice(:state, :work_status, :needs_attention),
        goal_provenance: App::GoalProvenancePayload.for(job),
        pr_number: job.pr_number || job.external_pr_number,
        priority: job.priority,
        created_at: job.created_at&.iso8601,
        updated_at: job.updated_at&.iso8601
      }
    end

    # Cross-job reference included in dependency lists.
    def job_reference_payload(job, dependency: nil)
      {
        id: job.id,
        issue_number: job.issue_number,
        issue_title: job.issue_title,
        state: job.state,
        repository: job.repository.slug,
        latest_deployment_stage: dependency ? App::DependencyGatePayload.for(dependency)[:latest_deployment_stage] : nil
      }
    end

    # Serialises one JobDependency.
    def dependency_payload(dependency)
      if dependency.pending?
        {
          pending: true,
          unresolved_ref: dependency.unresolved_slug,
          unresolved_ref_kind: dependency.pending_reference_kind,
          unresolved_ref_state: dependency.pending_reference_state,
          source: dependency.source,
          satisfaction_mode: dependency.satisfaction_mode,
          required_deployment_stage_name: dependency.required_deployment_stage_name
        }
      elsif dependency.depends_on_job
        job_reference_payload(dependency.depends_on_job, dependency: dependency).merge(dependency_requirement_payload(dependency))
      elsif dependency.depends_on_epic
        epic_reference_payload(dependency.depends_on_epic).merge(dependency_requirement_payload(dependency))
      end
    end

    def dependency_requirement_payload(dependency)
      {
        satisfaction_mode: dependency.satisfaction_mode,
        required_deployment_stage_name: dependency.required_deployment_stage_name,
        source: dependency.source
      }
    end

    # Cross-epic reference included in dependency lists.
    def epic_reference_payload(epic)
      {
        epic_id: epic.id,
        display_number: epic.display_number,
        title: epic.title,
        state: epic.state
      }
    end

    def deployment_stages_payload(job, plan: nil)
      return {} unless job.landed_sha.present?

      stages = App::DeploymentStagesPayload.for_job(job, plan: plan)
      stages ? { deployment_stages: stages } : {}
    end

    # Auto-approval audit trail — set only when a Job was auto-approved
    # via AutoApprovalRule or MainBranchRepairAutoApprover.
    def approval_evidence_payload(job)
      job.approval_evidence.presence ? { approval_evidence: job.approval_evidence } : {}
    end

    # Triage-classifier audit trail — set only when the Job was auto-invalidated.
    def invalidation_evidence_payload(job)
      job.invalidation_evidence.presence ? { invalidation_evidence: job.invalidation_evidence } : {}
    end

    # Landing-blocker one-shot override grant — requester identity/timestamp only;
    # the key/reason/used_at fields drive the actual override logic elsewhere.
    def landing_blocker_override_payload(job)
      return {} unless job.landing_blocker_override_requested_at.present?

      {
        landing_blocker_override_requested_at: job.landing_blocker_override_requested_at.iso8601,
        landing_blocker_override_requested_by: user_reference_payload(job.landing_blocker_override_requested_by_user)
      }
    end

    def user_reference_payload(user)
      return nil unless user

      {
        id: user.id,
        display_name: user.display_name,
        email_address: user.email_address
      }
    end

    def state_transition_history_payload(job)
      transitions = StateTransition.for_subject(job).recent.limit(50).preload(:user).map do |transition|
        {
          id: transition.id,
          from_state: transition.from_state,
          to_state: transition.to_state,
          event_name: transition.event_name,
          source: transition.source,
          user: user_reference_payload(transition.user),
          metadata: transition.metadata,
          created_at: transition.created_at&.iso8601
        }
      end
      transitions.any? ? { state_transitions: transitions } : {}
    end
  end
end
