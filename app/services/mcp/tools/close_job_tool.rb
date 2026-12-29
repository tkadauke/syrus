require "mcp"

module Mcp::Tools
  class CloseJobTool < MCP::Tool
    extend ProposalToolSupport
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)

    tool_name "close_job"

    description <<~DESC
      For a recovery decision pass operation close_no_change with reason not_needed
      or operation abandon with reason cancelled. Both recheck delivery evidence.
      Close a Syrus Job with a registered semantic reason. Agents must always
      provide a reason, plus references and notes when the reason requires
      them. The request is presented to the operator for confirmation when the
      selected reason or current permission policy requires it.
    DESC

    input_schema(
      properties: {
        job_id: { type: "integer", description: "Syrus Job id to close." },
        reason: { type: "string", enum: Job::ClosureReason.values, description: "Registered closure reason." },
        operation: { type: "string", enum: Repairs::JobOperation::CLOSURES.keys },
        references: {
          type: "array",
          items: {
            type: "object",
            properties: {
              type: { type: "string", enum: %w[job pr epic] },
              id: { type: "integer" }
            },
            required: %w[type id]
          },
          description: "Jobs, PRs, or Epics that replace or implement this Job."
        },
        note: { type: "string", maxLength: 1_000, description: "Explanation required by some reasons." }
      },
      required: %w[job_id reason]
    )

    class << self
      def call(job_id:, reason:, operation: nil, references: nil, note: nil, server_context:)
        return Mcp::Tools.invalid("reason is required") if reason.blank?
        definition = Job::ClosureReason.find(reason)
        return Mcp::Tools.invalid("unknown closure reason: #{reason}") unless definition

        references = Array(references)
        return Mcp::Tools.invalid("#{reason} requires at least one reference") if definition.requires_reference && references.empty?
        return Mcp::Tools.invalid("#{reason} requires a note") if definition.requires_note && note.to_s.strip.blank?
        return Mcp::Tools.invalid("note is too long (maximum is 1000 characters)") if note.to_s.length > 1_000

        job = find_job!(job_id)
        return Mcp::Tools.invalid(I18n.t("repairs.availability.execution_forbidden")) unless JobPolicy.new(current_user, job).manage_execution?
        return Mcp::Tools.invalid("#{job.slug} is already closed.") if job.closed?
        return Mcp::Tools.invalid("#{job.slug} cannot be closed from #{job.state}.") unless job.may_close?

        if operation
          return Mcp::Tools.invalid("operation and reason disagree") unless Repairs::JobOperation::CLOSURES[operation] == reason
          entry = Repairs::Availability.new(job).public_send(operation)
          return Mcp::Tools.invalid(entry.message) unless entry.available?
        end

        normalized_references = normalize_references!(job, references)
        context = McpToolContext.from_server_context(server_context)
        if !operation && autonomous_coworker_close?(context:, job:, definition:, arguments: {
          job_id:, reason:, references: references.presence, note: note.to_s.presence
        }.compact)
          StateTransition.with_source("operator", user: context.user, reason: definition.reason,
                                      metadata: { "actor_type" => "coworker", "actor_id" => context.agent_actor.id,
                                                  "chat_session_id" => context.chat_session.id, "via" => "tool" }) do
            Repairs::JobOperation.with_execution_lock(job, context.user) do
              job.cancel_active_execution!
              job.close_with_reason!(definition.reason, references: normalized_references, note:)
            end
          end
          return Mcp::Tools.success(
            state: job.reload.state, job_id: job.id, closure_reason: definition.reason,
            message: "Closed #{job.slug} as #{definition.reason}."
          )
        end

        pending_action = create_pending_action_for_current_message!(
          server_context,
          server_context.fetch(:chat_session),
          action: "close_job",
          payload: {
            "job_id" => job.id,
            "closure_reason" => definition.reason,
            "operation" => operation,
            "references" => normalized_references,
            "note" => note.to_s.strip.presence
          }.compact,
          requested_by: "agent",
          reason: note.to_s.strip.presence || definition.reason.humanize,
          subject: context.agent_actor
        )

        # A coworker's repository-scoped autonomy rule covers closing its own
        # Job the way cancelling did: only with an unsuccessful reason. A
        # successful reason satisfies dependents, so it keeps confirmation.
        autonomous = !operation && !definition.success &&
          AuthorizationSupport.complete_autonomous_pending_action!(pending_action, server_context, job:)

        Mcp::Tools.success(
          pending_action_id: pending_action.id,
          state: pending_action.reload.state,
          job_id: job.id,
          closure_reason: definition.reason,
          message: autonomous ? "Closed #{job.slug} as #{definition.reason}." : "Close #{job.slug} as #{definition.reason}? Operator confirmation is required."
        )
      rescue ActiveRecord::RecordInvalid, ArgumentError => e
        Mcp::Tools.invalid(e.message)
      end

      private

      def normalize_references!(job, references)
        references.map do |reference|
          reference = reference.to_h.stringify_keys
          type = reference.fetch("type").to_s
          id = Integer(reference.fetch("id"))
          raise ArgumentError, "reference type must be job, pr, or epic" unless %w[job pr epic].include?(type)

          case type
          when "job"
            target = find_job!(id)
            raise ArgumentError, "a Job cannot reference itself as its closure replacement" if target == job
            raise ArgumentError, "referenced Job must belong to the same repository" unless target.repository_id == job.repository_id
          when "epic"
            epic = Epic.find(id)
            raise ArgumentError, "referenced Epic must belong to the same repository" unless epic.repository_id == job.repository_id
          when "pr"
            recorded_jobs = job.repository.jobs.where.not(id: job.id)
            recorded = recorded_jobs.where(pr_number: id).or(recorded_jobs.where(external_pr_number: id)).exists? ||
              JobPrLink.joins(:job).where.not(job_id: job.id)
                .where(jobs: { repository_id: job.repository_id }, pr_number: id).exists?
            raise ArgumentError, "referenced PR must be recorded in the same repository" unless recorded
          end
          { "type" => type, "id" => id }
        end
      end

      def autonomous_coworker_close?(context:, job:, definition:, arguments:)
        actor = context.agent_actor
        return false unless definition.agent_without_confirmation
        return false unless actor&.respond_to?(:kind) && actor.kind == "coworker"
        return false unless job.origin == "coworkers" && job.origin_id.to_s == actor.id.to_s

        descriptor = McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == self }&.descriptor
        descriptor && context.permission_authorized_for?(tool_name: tool_name, descriptor:, arguments:)
      end
    end
  end
end
