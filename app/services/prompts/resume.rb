module Prompts
  class Resume
    def initialize(guidance: nil)
      @guidance = guidance.to_s.strip.presence
    end

    def to_s
      prompt = <<~PROMPT.strip
        Continue the interrupted work from the resumed session.

        Inspect the current repository state, account for any prior partial changes,
        and finish the original task without repeating completed work.
      PROMPT
      return prompt unless @guidance

      "#{prompt}\n\nAdditional context from the operator:\n\n#{@guidance}"
    end
  end
end
