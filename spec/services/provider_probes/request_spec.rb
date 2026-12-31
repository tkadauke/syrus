require "rails_helper"

RSpec.describe ProviderProbes::Request do
  def invocation(**overrides)
    AgentInvocation::Result.new(**{
      turns: 1, exit_status: 0, timed_out: false, is_error: false, outcome: "success",
      final_text: nil, session_id: nil, process_outcome: "succeeded", silent_timed_out: false
    }.merge(overrides))
  end

  let_it_be(:user) { Factories.user(admin: true, agent_provider: "codex", codex_api_key: "test-key") }
  let(:probe) { ProviderProbe.new(user:, provider: "codex", worker_os: "linux") }
  let(:request) { described_class.new(probe:, runner: ->(**) { }) }

  it "classifies every result for every registered provider through the one-shot seam" do
    cases = {
      "passed" => invocation,
      "start_failed" => invocation(exit_status: nil, outcome: "process_start_failed", process_outcome: "process_start_failed"),
      "tool_not_called" => invocation,
      "wrong_arguments" => invocation,
      "timeout" => invocation(exit_status: nil, timed_out: true, process_outcome: "timed_out"),
      "provider_error" => invocation(exit_status: 1, is_error: true, outcome: "authentication_error", process_outcome: "process_failed")
    }

    AgentProviders.providers.each do |provider|
      cases.each do |expected_code, agent_result|
        allow(provider).to receive(:invoke_one_shot) do |**options|
          output_path = options.fetch(:mcp_servers).fetch(described_class::SERVER_NAME).fetch(:args).first
          expected_arguments = JSON.parse(options.fetch(:prompt).lines.last)
          File.write(output_path, JSON.generate(expected_code == "wrong_arguments" ? expected_arguments.merge("value" => "wrong") : expected_arguments)) if %w[passed wrong_arguments].include?(expected_code)
          agent_result
        end

        result = request.invoke(provider)

        expect(result.code).to eq(expected_code), "#{provider.provider_key} did not map #{expected_code}"
      end
    end
  end
end
