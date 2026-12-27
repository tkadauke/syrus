require "mcp"

module Mcp::Tools
  # Called by a Coding Mode chat agent only after the operator explicitly asks
  # for the emergency-land escape hatch in the current turn. Queues an operator
  # confirmation; the actual landing happens only after confirmation.
  class EmergencyLandTool < MCP::Tool
    extend JobLifecycleToolSupport
    extend ProposalToolSupport

    tool_name "emergency_land"

    description <<~DESC
      Skips Syrus's grader, adversarial-review, and visual-review pipeline
      entirely and lands the change by opening (if needed) and merging the PR.
      With job_id it lands an eligible, already-pushed Job branch; without
      job_id it captures the active clean, committed Coding Mode checkout into
      a new audit Job. Calling the tool creates only a pending action; after
      confirmation, landing runs on the chat worker without admission control,
      a Workflow, or a WorkUnit. The caller must have repository-admin
      permission and the emergency_land feature must be on. This is an
      incident-response escape hatch, not a normal
      handoff path. Call it ONLY when the operator has explicitly and
      unambiguously asked for an emergency or urgent land in this turn, such as
      "emergency land this now" or "skip review and land". Never call this
      proactively -- not because graders are slow, not because tests are
      failing, and not because you inferred urgency yourself. If the operator
      has not said this explicitly in this turn, use complete_implement_step or
      submit_coding_changes instead.
    DESC

    input_schema(
      properties: {
        job_id: { type: "integer", description: "Existing Syrus Job id. Omit to submit the active checkout directly." },
        repository_id: { type: "integer", description: "Repository for direct submission; defaults to the attached repository." },
        title: { type: "string", description: "Audit Job and PR title for direct submission." },
        description: { type: "string", description: "Short incident-change description for direct submission." },
        branch_name: {
          type: "string",
          description: "Existing Job branch (must match its recorded branch), or active checkout branch for direct submission."
        }
      },
      required: []
    )

    class << self
      def call(job_id: nil, repository_id: nil, title: nil, description: nil, branch_name: nil, server_context:)
        chat_session = server_context.fetch(:chat_session)
        job, error = job_id.present? ? find_job(job_id) : [ nil, nil ]
        return error if error

        normalized_branch = GitBranchName.normalize(branch_name)
        repository = job&.repository || resolve_repository(chat_session, repository_id)
        validation_error = validate_request(chat_session: chat_session, job: job, repository: repository,
          branch_name: normalized_branch, title: title, description: description)
        return validation_error if validation_error
        if job
          eligibility = EmergencyLand::Eligibility.call(chat_session: chat_session, job: job, repository: repository,
            branch_name: normalized_branch, title: title, description: description)
          availability = Repairs::Availability.check(job, :emergency_land, eligibility: eligibility)
          return Mcp::Tools.invalid(availability.message) unless availability.available?
        end

        payload = {
          "chat_session_id" => chat_session.id,
          "job_id" => job&.id,
          "repository_id" => repository.id,
          "branch_name" => normalized_branch.presence || job&.branch_name || current_checkout_branch(chat_session, repository),
          "head_sha" => confirmed_head_sha(chat_session, repository, job),
          "title" => title.to_s.strip.presence,
          "description" => description.to_s.strip.presence
        }
        existing_action = pending_landing_action_for(chat_session, job, payload)
        if existing_action
          return pending_action_response(existing_action) if existing_action.action == "emergency_land"

          return Mcp::Tools.invalid("A complete_implement_step confirmation is already pending for #{job.slug}; resolve it before requesting emergency_land.")
        end

        pending_action = create_pending_action_for_current_message!(
          server_context,
          chat_session,
          action: "emergency_land",
          payload: payload,
          requested_by: "agent"
        )

        pending_action_response(pending_action)
      rescue ActiveRecord::RecordInvalid => e
        invalid_record(e)
      end

      private

      def find_job(job_id)
        normalized_id = Integer(job_id, exception: false)
        return [ nil, Mcp::Tools.invalid("job_id is required") ] unless normalized_id

        job = Job.find_by(id: normalized_id)
        return [ nil, Mcp::Tools.invalid("job not found: #{normalized_id}") ] unless job

        [ job, nil ]
      end

      def validate_request(chat_session:, job:, repository:, branch_name:, title:, description:)
        eligibility = EmergencyLand::Eligibility.call(chat_session: chat_session, job: job, repository: repository,
          branch_name: branch_name, title: title, description: description)
        Mcp::Tools.invalid(eligibility.message) unless eligibility.eligible?
      end

      def resolve_repository(chat_session, repository_id)
        repository_id.present? ? Repository.accessible_to(chat_session.user).active.find_by(id: repository_id) : chat_session.repository
      end

      def current_checkout_branch(chat_session, repository)
        ChatWorkspace.coding_checkout_snapshot(chat_session, repository)[:current_branch].presence
      rescue StandardError
        nil
      end

      def confirmed_head_sha(chat_session, repository, job)
        if job
          RepositoryContent.for(repository, user: job.user)
            .resolve(job.branch_name, max_age: 0).id
        else
          ChatWorkspace.coding_checkout_snapshot(chat_session, repository)[:full_head_sha].presence
        end
      end

      def pending_landing_action_for(chat_session, job, payload)
        actions = chat_session.pending_actions
          .where(action: %w[complete_implement_step emergency_land])
          .where(state: %w[queued pending confirming])

        actions.find do |action|
          if action.action == "emergency_land"
            action.payload.to_h == payload
          else
            job.present? && action.payload.to_h["job_id"].to_i == job.id
          end
        end
      end

      def pending_action_response(pending_action)
        Mcp::Tools.success(
          pending_action_id: pending_action.id,
          state: pending_action.state,
          message: "Emergency land requires operator confirmation."
        )
      end
    end
  end
end
