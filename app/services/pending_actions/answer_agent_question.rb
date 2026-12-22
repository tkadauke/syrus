module PendingActions
  # Operator-confirmed answer to an open workflow question proposed by a chat.
  # Visibility, Job write access and question state are re-checked at
  # confirmation time: the question may have been answered, withdrawn or timed
  # out since the card was created.
  class AnswerAgentQuestion < Base
    action_key "answer_agent_question"

    def execute
      question = open_question!
      progress!("Answering workflow question #{question.id}...")
      unless AgentQuestions::Answer.call(question: question, answers: payload["answers"], answered_by: user, source: "chat_tool")
        raise ArgumentError, "The question was closed (answered, withdrawn or timed out) before it could be answered."
      end

      question.reload
    end

    def execution_label
      "Answering workflow question..."
    end

    def validate_payload(errors)
      errors.add(:payload, "question_id is required") unless payload["question_id"].present?
      errors.add(:payload, "answers are required") unless payload["answers"].is_a?(Array) && payload["answers"].any?
      errors.add(:reason, "is required") if reason.blank?
    end

    def action_detail
      "question_id: #{payload["question_id"]}"
    end

    def presentation_label
      I18n.t("server.mcp.answer_agent_question_confirmation.label", job: presentation_job_slug)
    end

    def presentation_detail
      question = AgentQuestion.find_by(id: payload["question_id"])
      answers = Array(payload["answers"])
      lines = Array(question&.questions).each_with_index.map do |entry, index|
        I18n.t("server.mcp.answer_agent_question_confirmation.detail_line",
               question: entry["question"], answer: Array(answers[index]).join(", "))
      end
      lines.presence&.join("\n") || answers.map { |answer| Array(answer).join(", ") }.join("\n")
    end

    private

    def open_question!
      question = AgentQuestion.active.where.not(run_id: nil).joins(run: :job)
        .merge(Job.visible_to(user)).find_by(id: payload["question_id"])
      raise ArgumentError, "The question is no longer open (answered, withdrawn or timed out)." unless question
      raise ArgumentError, "Answering requires write access to the Job." unless JobPolicy.new(user, question.run.job).write?
      raise ArgumentError, "The proposed answers no longer match the question." unless question.normalize_answers(payload["answers"])

      question
    end
  end
end
