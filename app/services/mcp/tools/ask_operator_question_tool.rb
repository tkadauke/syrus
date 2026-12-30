require "mcp"

module Mcp::Tools
  class AskOperatorQuestionTool < MCP::Tool
    tool_name "ask_user_question"

    description <<~DESC
      Ask the operator 1 to 4 structured questions and park this workflow step until all are answered.
      Batch every question you can foresee into this call. Every question must state a default in the
      separate defaults array. Choice questions still accept a free-form answer. Immediately end your
      turn after calling this tool. Use report_cannot_proceed only for genuine capability gaps that an
      operator answer cannot resolve.

      #{QuestionEagerness::Base::QUESTION_GUIDANCE}

      Every option you offer must be executable by this Run immediately after the answer: answering
      resumes this Run right away and nothing schedules a later retry. Do not offer options that claim you
      will wait for an external event, resume or re-run yourself or the Job later, or create a follow-up
      only after something lands. If an option depends on the operator retrying, holding, or changing Job
      state later, state that plainly as an operator action. propose_job creates a real, operator-gated Job
      in triaging now (optionally ordered after existing Jobs via depends_on_job_ids); it is not a delayed
      continuation and must not defer acceptance criteria of the current Job.
    DESC

    input_schema(
      properties: {
        questions: {
          type: "array", minItems: 1, maxItems: 4,
          items: {
            type: "object",
            properties: {
              question: { type: "string" },
              options: { type: "array", items: { type: "string" } },
              multiple: { type: "boolean" }
            },
            required: %w[question]
          }
        },
        defaults: { type: "array", minItems: 1, maxItems: 4, items: {}, description: "One default answer per question." }
      },
      required: %w[questions defaults]
    )

    class << self
      def call(questions:, defaults:, server_context:)
        run = Mcp::Tools.run_from_context(server_context)
        normalized = AgentQuestion.normalize_questions(questions)
        return Mcp::Tools.invalid("questions must contain 1 to 4 well-formed questions") unless normalized

        policy = AgentQuestions::PolicyResolution.for(run.job)
        question = AgentQuestion.create!(
          run: run, questions: normalized, defaults: defaults, asked_at: Time.current,
          times_out_at: policy.timeout && Time.current + policy.timeout
        )
        AgentQuestionTimeoutJob.set(wait_until: question.times_out_at).perform_later(question.id) if question.times_out_at
        Mcp::Tools.write_log(run, "[mcp] workflow question ##{question.id} recorded; awaiting operator answer")
        Steps.handler_for(run.step.kind).record_operator_question(
          run:, resolution: policy, question_count: normalized.length
        )
        Mcp::Tools.success(question_id: question.id, message: I18n.t("agent_questions.recorded"))
      rescue ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
      end
    end
  end
end
