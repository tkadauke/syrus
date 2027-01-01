module AgentQuestions
  class Resume
    def self.call(question) = new(question).call

    def initialize(question)
      @question = question
      @run = question.run
    end

    def call
      resumed = transition!
      reenqueue! if resumed
      resumed
    end

    # Moves the parked Run, Step and Workflow back to work inside the
    # caller's transaction, so an answer that cannot resume rolls back with
    # it. Returns whether the Run must be re-enqueued after commit.
    def transition!
      Run.transaction do
        Lineage.lock!(@run)
        @run.reload(lock: true)
        step = @run.step.reload(lock: true)
        workflow = step.workflow.reload(lock: true)
        awaiting = @run.awaiting_answer? && step.awaiting_answer?
        blocked = @run.blocked? && step.blocked? && workflow.blocked?
        return false unless awaiting || blocked
        return false if workflow.terminal? && !blocked
        return false if workflow.job&.closed?

        if resumable_session?
          @run.prompt = answer_prompt
          @run.parent_session_id = @run.provider_session.session_id
        else
          @run.prompt = fallback_prompt
        end
        @run.finished_at = nil
        step.finished_at = nil
        workflow.finished_at = nil
        workflow.resume_from_answer! if workflow.may_resume_from_answer?
        @run.resume_from_answer!
        step.resume_from_answer!
        clear_answered_cannot_proceed!(workflow)
      end
      true
    end

    # After the transition commits; the revive takes its own locks.
    def reenqueue!
      revive_tail_cancelled_by_block!
      @run.reenqueue!
    end

    private

    # The answer resolves this Run's cannot-proceed report. The resumed turn
    # is the same Run, and a step treats a report naming its Run as this
    # turn's outcome, so a stale one re-blocked a resumed agent that had
    # finished the work, and asked the operator the same question again.
    def clear_answered_cannot_proceed!(workflow)
      return unless workflow.artifact("cannot_proceed").to_h["run_id"].to_i == @run.id

      workflow.set_artifact!("cannot_proceed", nil)
    end

    # Blocking a Step cancels the queued Steps behind it
    # (Steps::LifecyclePropagation#blocked!) so the Workflow can park. The
    # answer resumes that Step, so the Steps it cancelled are queued again;
    # otherwise the resumed Step succeeded into a cancelled tail and the
    # Workflow failed with nothing left to run. It runs before the Run is
    # enqueued again, in its own transaction, locking Workflow then Steps.
    # A Step that gained a Run meanwhile, or was cancelled for another reason,
    # is left alone.
    def revive_tail_cancelled_by_block!
      step = @run.step
      Workflow.transaction do
        step.workflow.lock!
        cursor = step.reload(lock: true).next_step
        while cursor
          revive_cancelled_by_block!(cursor.lock!, step)
          cursor = cursor.next_step
        end
      end
    end

    def revive_cancelled_by_block!(cursor, step)
      details = cursor.details.to_h
      return unless cursor.cancelled? && cursor.runs.none? &&
        details["cancelled_reason"] == Steps::LifecyclePropagation::BLOCKED_REASON && details["cancelled_source_step_id"] == step.id

      cursor.update_columns(
        state: "queued", started_at: nil, finished_at: nil, cancellation_reason: nil,
        details: details.except(*Step::CANCELLATION_DETAIL_KEYS), updated_at: Time.current
      )
    end

    def resumable_session?
      @run.provider_session&.session_id.present?
    end

    def fallback_prompt
      [ @run.prompt, answer_prompt ].compact.join("\n\n")
    end

    def answer_prompt
      resolution = @question.answer_source == "timeout" ? "The answer timeout applied your stated defaults." : "The operator answered your earlier questions."
      "#{resolution}\n\n#{answer_text}\n\nContinue the step using these answers."
    end

    def answer_text
      @question.questions.each_with_index.map do |item, index|
        answer = @question.answers[index]
        "Q#{index + 1}: #{item['question']}\nA#{index + 1}: #{Array(answer).join(', ')}"
      end.join("\n\n")
    end
  end
end
