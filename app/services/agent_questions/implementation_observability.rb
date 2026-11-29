module AgentQuestions
  class ImplementationObservability
    def self.started(run:, resolution:, log:)
      log.call(
        "[agent_questions] eligible=true asked=false " \
        "eagerness=#{resolution.eagerness} eagerness_source=#{resolution.eagerness_source} " \
        "answer_timeout_seconds=#{resolution.timeout&.to_i || 'off'} " \
        "answer_timeout_source=#{resolution.timeout_source}"
      )
      ingest(run:, resolution:, asked: false)
    end

    def self.asked(run:, resolution:, question_count:)
      ingest(run:, resolution:, asked: true, question_count:)
    end

    def self.ingest(run:, resolution:, asked:, question_count: nil)
      context = {
        job_id: run.job_id, workflow_id: run.step.workflow_id, run_id: run.id,
        step_kind: run.step.kind, question_eagerness: resolution.eagerness,
        question_eagerness_source: resolution.eagerness_source,
        answer_timeout_seconds: resolution.timeout&.to_i,
        answer_timeout_source: resolution.timeout_source, asked_question: asked
      }
      context[:question_count] = question_count if question_count
      OperationalLogging.ingest(
        level: "info", source: "agent_questions",
        message: asked ? "eligible implementation Run asked an operator question" : "eligible implementation Run started",
        context:
      )
    end
    private_class_method :ingest
  end
end
