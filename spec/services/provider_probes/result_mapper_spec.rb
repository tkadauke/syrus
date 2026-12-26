require "rails_helper"

RSpec.describe ProviderProbes::ResultMapper do
  def invocation(**overrides)
    defaults = {
      turns: 1, exit_status: 0, timed_out: false, is_error: false, outcome: "success",
      final_text: nil, session_id: nil, process_outcome: "succeeded", silent_timed_out: false
    }
    AgentInvocation::Result.new(**defaults.merge(overrides))
  end

  let(:arguments) { { "nonce" => "abc", "value" => "syrus-provider-probe" } }

  it "maps every typed result without reading provider text" do
    cases = [
      [ invocation, arguments, "passed" ],
      [ invocation(outcome: "process_start_failed", exit_status: nil), nil, "start_failed" ],
      [ invocation, nil, "tool_not_called" ],
      [ invocation, arguments.merge("value" => "wrong"), "wrong_arguments" ],
      [ invocation(timed_out: true, exit_status: nil), nil, "timeout" ],
      [ invocation(exit_status: 1, is_error: true, outcome: "authentication_error", process_outcome: "process_failed"), nil, "provider_error" ]
    ]

    cases.each do |agent_result, tool_call, expected|
      result = described_class.call(invocation: agent_result, tool_call:, expected_arguments: arguments)
      expect(result.code).to eq(expected)
    end
  end

  it "preserves the provider's structured error code" do
    result = described_class.call(
      invocation: invocation(exit_status: 1, is_error: true, outcome: "authentication_error", process_outcome: "process_failed"),
      tool_call: nil, expected_arguments: arguments
    )

    expect(result.provider_error_code).to eq("authentication_error")
  end
end
