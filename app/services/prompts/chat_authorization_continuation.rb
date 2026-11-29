require "json"

module Prompts
  class ChatAuthorizationContinuation
    def initialize(payload)
      @payload = payload
    end

    def to_s
      <<~PROMPT.strip
        This is a Syrus authorization-continuation control event, not operator-authored chat text. Resume the operator's original task in this fresh agent turn. Treat the supplied authorized tool result or denial as the exact result of the interrupted tool call; do not execute that call again.

        If meaningful work remains on the original task, perform it now and report the outcome. If no further work remains, respond with a concise acknowledgment or result appropriate to the approval or denial.

        Do not ask a generic readiness question such as “What should I work on?” Do not restate your role, operating instructions, or general Syrus Chat guidance.

        Authorization event:
        #{JSON.pretty_generate(@payload)}
      PROMPT
    end
  end
end
