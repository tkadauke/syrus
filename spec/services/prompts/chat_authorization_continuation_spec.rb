require "rails_helper"

RSpec.describe Prompts::ChatAuthorizationContinuation do
  subject(:prompt) { described_class.new(payload).to_s }

  let(:payload) do
    {
      "type" => "authorization_continuation",
      "outcome" => "approved",
      "tool_result" => { "value" => 7 }
    }
  end

  it "defines the fresh-turn response contract for an approved chat continuation" do
    expect(prompt).to include(
      "Syrus authorization-continuation control event, not operator-authored chat text",
      "Resume the operator's original task",
      "exact result of the interrupted tool call; do not execute that call again",
      "If meaningful work remains on the original task, perform it now and report the outcome",
      "If no further work remains, respond with a concise acknowledgment or result",
      "Do not ask a generic readiness question such as “What should I work on?”",
      "Do not restate your role, operating instructions",
      '"outcome": "approved"',
      '"value": 7'
    )
  end

  it "applies the same response contract to a denial" do
    payload["outcome"] = "denied"
    payload.delete("tool_result")
    payload["denial"] = { "code" => "authorization_denied", "reason" => "Operator declined" }

    expect(prompt).to include(
      "Resume the operator's original task",
      "supplied authorized tool result or denial",
      '"outcome": "denied"',
      '"reason": "Operator declined"'
    )
  end
end
