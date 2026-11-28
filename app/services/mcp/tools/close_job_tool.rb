require "mcp"

module Mcp::Tools
  class CloseJobTool < MCP::Tool
    extend ProposalToolSupport
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)

    tool_name "close_job"

    description <<~DESC
      Close a Syrus Job with a registered semantic reason. Agents must always
      provide a reason, plus references and notes when the reason requires
      them. The request is presented to the operator for confirmation when the
      selected reason or current permission policy requires it.
    DESC

    input_schema(
      properties: {
        job_id: { type: "integer", description: "Syrus Job id to close." },
        reason: { type: "string", enum: Job::ClosureReason.values, description: "Registered closure reason." },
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
      def call(job_id:, reason:, references: nil, note: nil, server_context:)
        definition = Job::ClosureReason.find(reason)
        return Mcp::Tools.invalid("reason is required") if reason.blank?
        return Mcp::Tools.invalid("unknown closure reason: #{reason}") unless definition

        references = Array(references)
        return Mcp::Tools.invalid("#{reason} requires at least one reference") if definition.requires_reference && references.empty?
        return Mcp::Tools.invalid("#{reason} requires a note") if definition.requires_note && note.to_s.strip.blank?
        return Mcp::Tools.invalid("note is too long (maximum is 1000 characters)") if note.to_s.length > 1_000

        job = find_job!(job_id)
        return Mcp::Tools.invalid("#{job.slug} is already closed.") if job.closed?
        return Mcp::Tools.invalid("#{job.slug} cannot be closed from #{job.state}.") unless job.may_close?

        normalized_references = normalize_references!(job, references)
        context = McpToolContext.from_server_context(server_context)
        pending_action = create_pending_action_for_current_message!(
          server_context,
          server_context.fetch(:chat_session),
          action: "close_job",
          payload: {
            "job_id" => job.id,
            "closure_reason" => definition.reason,
            "references" => normalized_references,
            "note" => note.to_s.strip.presence
          }.compact,
          requested_by: "agent",
          reason: note.to_s.strip.presence || definition.reason.humanize,
          subject: context.agent_actor
        )

        Mcp::Tools.success(
          pending_action_id: pending_action.id,
          state: pending_action.state,
          job_id: job.id,
          closure_reason: definition.reason,
          message: "Close #{job.slug} as #{definition.reason}? Operator confirmation is required."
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
          end
          { "type" => type, "id" => id }
        end
      end
    end
  end
end
