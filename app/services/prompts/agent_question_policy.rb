module Prompts
  class AgentQuestionPolicy
    def initialize(resolution:)
      @resolution = resolution
    end

    def to_s
      [
        QuestionEagerness::Base.for(@resolution.eagerness).prompt,
        "Effective eagerness source: #{@resolution.eagerness_source}. " \
          "Answer timeout: #{@resolution.timeout ? @resolution.timeout.inspect : 'off'} " \
          "(source: #{@resolution.timeout_source})."
      ].join("\n\n")
    end
  end
end
