require "mcp"

module Mcp::Tools
  class SubmitChatFeedbackTool < MCP::Tool
    extend ProposalToolSupport
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)

    tool_name "submit_chat_feedback"

    description <<~DESC
      Propose operator feedback on a job for confirmation before triggering a new agent workflow that will improve the implementation. Call this only after discussing the feedback with the operator and reaching agreement on what to change. For a running or queued job, feedback is queued until the job reaches an actionable state. Confirmed feedback on an approved job will unapprove it. Use `list_job_workflows` first to confirm there is no active chat_feedback workflow already running.
      Pass `media` to attach a whiteboard snapshot or pasted screenshot to the feedback -- useful for pointing at a visible bug. Call save_canvas first to get a snapshot ID, or use list_chat_media to see available refs.
    DESC

    input_schema(
      properties: {
        job_id: { type: "integer", description: "Syrus Job id to improve." },
        feedback: { type: "string", description: "Markdown feedback from the operator, typically 1-5 paragraphs describing what to change." },
        media: {
          type: "array",
          items: { type: "string" },
          description: "Media references to attach to the Job, e.g. \"snapshot:42\" or \"chat_image:123\". Omit if no media is relevant."
        }
      },
      required: %w[job_id feedback]
    )

    class << self
      def call(job_id:, feedback:, server_context:, media: [])
        chat_session = server_context.fetch(:chat_session)
        job_id = Integer(job_id, exception: false)
        return Mcp::Tools.invalid("job_id is required") unless job_id

        feedback = feedback.to_s.strip
        return Mcp::Tools.invalid("feedback is required") if feedback.blank?

        media_refs = normalize_string_list(media)
        media_error = validate_media_refs(chat_session, media_refs)
        return Mcp::Tools.invalid(media_error) if media_error

        job = find_job!(job_id)

        blocked_implementation = BlockedImplementationFeedback.applicable?(job)
        if (job.running? || job.queued?) && !blocked_implementation
          pending_action = chat_session.pending_actions.create!(
            action: "submit_chat_feedback",
            state: "queued",
            payload: feedback_payload(job:, feedback:, media_refs:, server_context:),
            requested_by: "agent"
          )

          return Mcp::Tools.success(
            pending_action_id: pending_action.id,
            state: pending_action.state,
            status: "queued",
            message: "Feedback queued - will appear for your confirmation once #{job.slug} finishes its current run."
          )
        end

        unless actionable?(job) || blocked_implementation
          return Mcp::Tools.invalid("#{job.state} jobs are not actionable for chat feedback; the job must be implemented or approved, or its implementation blocked.")
        end
        # A blocked feedback workflow still holds its WorkUnit, so it reads as
        # active; it is the work this feedback retires, not a competing run.
        if active_chat_feedback_workflow?(job) && !blocked_implementation
          return Mcp::Tools.invalid("a chat_feedback workflow is already queued or running for this job")
        end

        pending_action = create_pending_action_for_current_message!(
          server_context,
          chat_session,
          action: "submit_chat_feedback",
          payload: feedback_payload(job:, feedback:, media_refs:, server_context:),
          requested_by: "agent"
        )

        autonomous = AuthorizationSupport.complete_autonomous_pending_action!(pending_action, server_context, job:)

        Mcp::Tools.success(
          pending_action_id: pending_action.id,
          state: pending_action.reload.state,
          message: if job.failed?
            autonomous ? "Chat feedback saved and will be applied on recovery." : "Chat feedback requires operator confirmation and will be applied on recovery."
                   else
            autonomous ? "Chat feedback submitted." : "Chat feedback requires operator confirmation."
                   end
        )
      rescue ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
      end

      private

      def feedback_payload(job:, feedback:, media_refs:, server_context:)
        context = McpToolContext.from_server_context(server_context)
        payload = { "job_id" => job.id, "feedback" => feedback, "media" => media_refs }
        return payload unless context.agent_actor

        source = {
          "type" => "coworker",
          "chat_session_id" => context.chat_session.id,
          "agent_provider" => context.chat_session.effective_chat_provider,
          "coworker_id" => context.agent_actor.id,
          "coworker_handle" => context.agent_actor.handle,
          "coworker_name" => context.agent_actor.name
        }
        payload.merge("feedback_source" => source)
      end

      def actionable?(job)
        job.implemented? || job.approved? || job.failed?
      end

      def active_chat_feedback_workflow?(job)
        WorkUnits::Ownership.active_for_job_kind?(job, "chat_feedback")
      end

      def validate_media_refs(chat_session, media_refs)
        media_refs.each do |ref|
          unless ChatMediaRef.valid?(ref)
            return "media contains invalid entry '#{ref}'; must be #{ChatMediaRef.expected_format}"
          end

          kind, id = ChatMediaRef.split(ref)
          source = ChatMediaSources.for_kind(kind)
          next unless source

          unless source.chat_media_exists?(chat_session: chat_session, id: id)
            return "media contains #{ref} that does not belong to this chat session"
          end
        end

        nil
      end
    end
  end
end
