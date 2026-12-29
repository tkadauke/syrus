require "mcp"

module Mcp::Tools
  class ReadEpicTool < MCP::Tool
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)

    tool_name "read_epic"

    description <<~DESC
      Read an Epic visible to this chat session's user, including its description,
      dependencies, dependent Epics, and child Jobs.
    DESC

    input_schema(
      properties: {
        id: { type: "integer", description: "Epic id to inspect." }
      },
      required: %w[id]
    )

    class << self
      include McpToolPayloads::JobPayload

      def call(id:, server_context:)
        epic = find_epic!(
          id,
          includes: [
            :repository,
            { depends_on_epics: :repository },
            { dependent_epics: :repository },
            { jobs: [ :repository, :deployment_stage_statuses, { dependencies: { depends_on_job: :repository } } ] }
          ]
        )
        child_jobs = visible_child_jobs(epic, current_user).to_a.sort_by { |job| [ job.created_at, job.id ] }
        deployment_stages_plan = RepoDeploymentStagesReader.for_repository(epic.repository) if child_jobs.any? { |job| job.landed_sha.present? }

        Mcp::Tools.success(
          epic: epic_payload(epic, child_jobs: child_jobs),
          child_jobs: child_jobs.map { |job| job_payload(job, deployment_stages_plan: deployment_stages_plan) }
        )
      end

      private

      def epic_payload(epic, child_jobs:)
        furthest_job = child_jobs.select(&:commits_behind_base).max_by(&:commits_behind_base)

        {
          id: epic.id,
          number: epic.number,
          display_number: epic.slug,
          title: epic.title,
          description: Mcp::Tools.truncate_text(epic.description, 32.kilobytes),
          state: epic.state,
          repository: epic.repository.slug,
          github_issue_url: epic.github_issue_url,
          auto_approve_mode: epic.auto_approve_mode,
          goal_provenance: App::GoalProvenancePayload.for(epic),
          depends_on_jobs: epic_job_requirements(epic),
          depends_on_epics: epic.depends_on_epics.order(:number).map { |dependency| epic_reference(dependency) },
          dependent_epics: epic.dependent_epics.order(:number).map { |dependent| epic_reference(dependent) },
          max_commits_behind_base: furthest_job&.commits_behind_base,
          furthest_behind_job: furthest_job ? { id: furthest_job.id, slug: furthest_job.slug } : nil,
          created_at: epic.created_at&.iso8601,
          updated_at: epic.updated_at&.iso8601
        }
      end

      def epic_job_requirements(epic)
        gates = epic.dependencies.where(depends_on_epic_id: nil)
          .includes(:unresolved_chat_proposal, depends_on_job: [ :repository, :deployment_stage_statuses ]).order(:id)
        jobs = Job.visible_to(current_user)
        jobs = jobs.where(id: mcp_context.allowed_job_ids) if mcp_context&.allowed_job_ids
        visible_ids = jobs.where(id: gates.filter_map(&:depends_on_job_id)).pluck(:id).to_set
        visible_cards = ChatProposal.visible_dependency_targets(current_user, chats: accessible_chat_sessions_scope)
          .where(id: gates.filter_map(&:unresolved_chat_proposal_id)).pluck(:id).to_set
        gates.filter_map do |gate|
          if gate.pending?
            next unless visible_cards.include?(gate.unresolved_chat_proposal_id)

            card = gate.unresolved_chat_proposal
            next unless card.direct_job_proposal?

            target = { pending: true, unresolved_ref: card.slug, unresolved_ref_state: card.state }
          else
            next unless visible_ids.include?(gate.depends_on_job_id)

            target = job_reference(gate.depends_on_job)
          end
          target.merge(App::DependencyGatePayload.for(gate), satisfied: gate.dependency_succeeded?)
        end
      end

      def visible_child_jobs(epic, user)
        Job.visible_to(user, scope: epic.jobs)
      end

      def epic_reference(epic)
        {
          id: epic.id,
          number: epic.number,
          display_number: epic.slug,
          title: epic.title,
          state: epic.state,
          repository: epic.repository.slug
        }
      end

      def job_payload(job, deployment_stages_plan: nil)
        {
          id: job.id,
          kind: job.kind,
          issue_number: job.issue_number,
          pr_number: job.pr_number || job.external_pr_number,
          internal_pr_number: job.pr_number,
          external_pr_number: job.external_pr_number,
          branch_name: job.branch_name,
          state: job.state,
          closure_reason: job.closure_reason,
          agent_provider: job.workflow_agent_provider,
          job_provider_setting: job.job_provider_setting,
          priority: job.priority,
          issue_title: job.issue_title,
          issue_body: Mcp::Tools.truncate_text(job.issue_body, 16.kilobytes),
          goal_provenance: App::GoalProvenancePayload.for(job),
          repository: job.repository.slug,
          landed_sha: job.landed_sha,
          commits_behind_base: job.commits_behind_base,
          depends_on_jobs: job.dependencies.order(:id).filter_map { |dependency| dependency_reference(dependency) },
          created_at: job.created_at&.iso8601,
          updated_at: job.updated_at&.iso8601
        }.merge(deployment_stages_payload(job, plan: deployment_stages_plan))
      end

      def dependency_reference(dependency)
        if dependency.pending?
          {
            pending: true,
            unresolved_ref: dependency.unresolved_slug,
            unresolved_ref_kind: dependency.pending_reference_kind,
            unresolved_ref_state: dependency.pending_reference_state,
            source: dependency.source
          }.merge(dependency_requirement_payload(dependency))
        elsif dependency.depends_on_job
          job_reference(dependency.depends_on_job, dependency: dependency).merge(dependency_requirement_payload(dependency))
        end
      end

      def job_reference(job, dependency: nil)
        {
          id: job.id,
          issue_number: job.issue_number,
          issue_title: job.issue_title,
          state: job.state,
          repository: job.repository.slug,
          latest_deployment_stage: dependency ? App::DependencyGatePayload.for(dependency)[:latest_deployment_stage] : nil
        }
      end
    end
  end
end
