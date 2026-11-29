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

        Effective eagerness: #{self.class.name.demodulize.underscore}. #{guidance}
      TEXT
    end
  end
end
