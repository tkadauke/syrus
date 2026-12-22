require "mcp"

module Mcp::Tools
  class AnswerAgentQuestionTool < MCP::Tool
    extend AdminPendingActionToolSupport

    tool_name "answer_agent_question"
    description <<~DESC
      Request approval to answer an open workflow question. This call only
      creates a pending action (confirmation card); nothing is answered, and
      the workflow step is not resumed, until the operator confirms it. Use it
      only when the operator asked you to answer the question or the answer was
      agreed with them in conversation, and never claim the answer was
      submitted before the confirmation outcome. `answers` has one entry per
      question, in order: a string (an option or free text) or, when the
      question is `multiple`, an array of strings. `reason` is the
      operator-facing summary of what was discussed. On confirmation the first
      valid answer wins and resumes its workflow step.
    DESC

    input_schema(
      properties: {
        question_id: { type: "integer", description: "Open question id from list_open_agent_questions." },
        answers: {
          type: "array", minItems: 1, maxItems: 4, items: {},
          description: "One entry per question, in order: option string or free text; an array of strings when the question is multiple."
        },
        reason: { type: "string", description: "Operator-facing summary of what was discussed and why this answer." }
      },
      required: %w[question_id answers reason]
    )

    class << self
      def call(question_id:, answers:, reason:, server_context:)
        chat_session = McpToolContext.from_server_context(server_context).owner_chat
        user = chat_session.user
        reason = reason.to_s.strip
        return Mcp::Tools.invalid("reason is required") if reason.empty?

        scope = AgentQuestion.active.where.not(run_id: nil).joins(run: :job).merge(Job.visible_to(user))
        question = scope.find_by(id: question_id)
        return Mcp::Tools.invalid("workflow question not found") unless question
        return Mcp::Tools.not_authorized unless JobPolicy.new(user, question.run.job).write?

        normalized = question.normalize_answers(answers)
        return Mcp::Tools.invalid("answers do not match the question: one entry per question, in order; arrays when multiple") unless normalized

        create_pending_admin_action(
          server_context: server_context,
          chat_session: chat_session,
          action: "answer_agent_question",
          payload: { "question_id" => question.id, "job_id" => question.run.job_id, "answers" => normalized },
          reason: reason,
          message: I18n.t("server.mcp.answer_agent_question_confirmation.message", job: question.run.job.slug)
        )
      end
    end
  end
end
