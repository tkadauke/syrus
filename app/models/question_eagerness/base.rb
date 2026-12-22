module QuestionEagerness
  class Base
    LEVELS = %w[autonomous independent balanced collaborative inquisitive].freeze
    def self.for(name)
      "QuestionEagerness::#{name.to_s.camelize}".constantize.new
    rescue NameError
      Balanced.new
    end

    def prompt
      <<~TEXT.strip
        Operator question policy

        The `ask_user_question` inbox is an intentional workflow mechanism, not a failure or unsupported interaction. Calling it parks this step; the operator's answer resumes this same provider session. Being one-shot or unattended does not forbid asking.

        Batch every foreseeable question into one call, give one defensible default for each question, and end the turn immediately after the tool call. Use `report_cannot_proceed` only for a capability or environment blocker that an operator answer cannot resolve.

        Every option you offer must be something this Run can carry out immediately after the answer arrives. Never offer an option that says you will stop and wait for an external event (prerequisites landing, a deploy, a review), resume or re-run yourself or the Job later, or create a follow-up only after something lands: answering resumes this Run right away and nothing schedules a future retry. If an option needs the operator to retry, hold, or change Job state later, say so plainly ("operator re-runs the Job once X lands") instead of presenting it as something you will do. `propose_job` creates a real, operator-gated Job in `triaging` now; it is not a delayed continuation and must not defer acceptance criteria of the current Job. Use its `depends_on_job_ids` to order a follow-up after existing Jobs. When prerequisites are unfinished, valid options are: do the executable safe subset now, propose a separately scoped dependent follow-up now, or report that you cannot proceed.

        Effective eagerness: #{self.class.name.demodulize.underscore}. #{guidance}
      TEXT
    end
  end
end
