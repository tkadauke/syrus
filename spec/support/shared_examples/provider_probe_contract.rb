# Contract every bundled agent provider's probe hook must meet. Each scenario
# runs ProviderProbes::Runner end to end against the provider class with its
# one-shot start path (`invoke_one_shot`) as the seam: the stub plays the
# provider's CLI, optionally recording tool calls on the probe's capture file
# exactly as the probe MCP server would, and returns the structured result a
# real start would.
#
# The including spec supplies `provider_class`.
RSpec.shared_examples "an agent provider probe" do
  let(:probe_user) { Factories.user }
  let(:probe) { ProviderProbe.request!(provider: provider_class.provider_key, worker_os: "linux", requested_by: probe_user) }
  let(:invocation) { {} }

  def result_for(**attrs)
    AgentInvocation::Result.new(
      **{ turns: 1, exit_status: 0, timed_out: false, is_error: false, outcome: "success", final_text: nil, session_id: nil }.merge(attrs)
    )
  end

  # Stubs the provider's start. `calls` is a lambda from the token the prompt
  # asked for to the argument hashes the probe tool records.
  def stub_start(result, calls: ->(_token) { [] })
    allow(provider_class).to receive(:configured_for_user?).and_return(true)
    allow(provider_class).to receive(:configured_for_account?).and_return(true)
    allow(provider_class).to receive(:invoke_one_shot) do |prompt:, mcp_servers:, **options|
      invocation.merge!(options.merge(prompt: prompt, mcp_servers: mcp_servers))
      capture = mcp_servers.fetch(ProviderProbes::Runner::SERVER_NAME).fetch(:args).last
      token = prompt[/token set to "([0-9a-f]+)"/, 1]
      File.write(capture, calls.call(token).map { |arguments| "#{JSON.generate(arguments)}\n" }.join)
      result
    end
  end

  def run_probe = ProviderProbes::Runner.new(probe).call.then { probe.reload }

  it "offers a probe that starts the provider with the probe prompt and MCP server" do
    stub_start(result_for, calls: ->(token) { [ { "token" => token } ] })

    run_probe

    expect(invocation[:prompt]).to include(ProviderProbes::Runner::TOOL_NAME)
    expect(invocation[:mcp_servers]).to include(ProviderProbes::Runner::SERVER_NAME)
    expect(invocation[:timeout]).to eq(ProviderProbes::Runner::TIMEOUT_SECONDS)
  end

  it "passes when the tool is called with the required arguments" do
    stub_start(result_for, calls: ->(token) { [ { "token" => token } ] })

    expect(run_probe).to have_attributes(result: "passed", result_code: nil, status: "completed")
  end

  it "reports tool_not_called when a clean start never calls the tool" do
    stub_start(result_for)

    expect(run_probe).to have_attributes(result: "tool_not_called", result_code: nil)
  end

  it "reports wrong_arguments when the tool is called with other arguments" do
    stub_start(result_for, calls: ->(_token) { [ { "token" => "not-the-token" } ] })

    expect(run_probe).to have_attributes(result: "wrong_arguments", result_code: nil)
  end

  it "reports timeout when the provider run timed out" do
    stub_start(result_for(timed_out: true, is_error: true, exit_status: nil, outcome: nil))

    expect(run_probe).to have_attributes(result: "timeout")
  end

  it "reports start_failed with the provider's start outcome" do
    stub_start(result_for(is_error: true, exit_status: 1, outcome: "process_start_failed"))

    expect(run_probe).to have_attributes(result: "start_failed", result_code: "process_start_failed")
  end

  it "reports start_failed when the MCP server could not start" do
    stub_start(result_for(is_error: true, exit_status: 1, outcome: "mcp_sidecar_failed"))

    expect(run_probe).to have_attributes(result: "start_failed", result_code: "mcp_sidecar_failed")
  end

  it "reports start_failed when the CLI command could not be executed" do
    stub_start(result_for(is_error: true, exit_status: 127, outcome: nil))

    expect(run_probe).to have_attributes(result: "start_failed", result_code: ProviderProbes::Classifier::COULD_NOT_START_CODE)
  end

  it "reports start_failed without starting when the provider is not configured for the user" do
    stub_start(result_for)
    allow(provider_class).to receive(:configured_for_user?).and_return(false)
    allow(provider_class).to receive(:configured_for_account?).and_return(false)

    expect(run_probe).to have_attributes(result: "start_failed", result_code: Syrus::Host::ProviderProbes::NOT_CONFIGURED_OUTCOME)
    expect(provider_class).not_to have_received(:invoke_one_shot)
  end

  it "reports provider_error with the typed problem code of the provider's outcome" do
    stub_start(result_for(is_error: true, exit_status: 1, outcome: ProviderAuthFailure::OUTCOME))

    expect(run_probe).to have_attributes(result: "provider_error", result_code: "provider_auth_expired")
  end

  it "reports provider_error with the outcome itself when it has no declared mapping" do
    stub_start(result_for(is_error: true, exit_status: 1, outcome: "some_new_outcome"))

    expect(run_probe).to have_attributes(result: "provider_error", result_code: "some_new_outcome")
  end

  it "never creates a Job, Workflow, Step or Run" do
    stub_start(result_for, calls: ->(token) { [ { "token" => token } ] })
    probe

    expect { run_probe }.not_to change { [ Job.count, Workflow.count, Step.count, Run.count ] }
  end
end
