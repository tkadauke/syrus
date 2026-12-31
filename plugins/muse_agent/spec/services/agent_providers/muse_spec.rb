require "rails_helper"
require_relative "../../support/muse_spec_support"
require "tmpdir"

RSpec.describe AgentProviders::Muse do
  include MuseSpecSupport

  before do
    muse_plugin.update!(enabled: true)
  end

  describe "plugin interface" do
    it "includes Syrus::Plugin::AgentProvider" do
      expect(described_class).to include(Syrus::Plugin::AgentProvider)
    end

    it "has provider_key 'muse'" do
      expect(described_class.provider_key).to eq("muse")
    end

    it "has display_name 'Muse Code'" do
      expect(described_class.display_name).to eq("Muse Code")
    end

    it "reports available?" do
      expect(described_class.available?).to eq(true)
    end

    it "provider_key matches provider for backward compat" do
      expect(described_class.provider_key).to eq(described_class.provider)
    end

    it "uses Muse MCP tool names" do
      expect(described_class.mcp_tool_name("submit_summary", server_name: "syrus-mcp-sidecar"))
        .to eq("mcp__syrus_mcp_sidecar__submit_summary")
    end
  end

  let(:user) { Factories.user(muse_api_key: "muse-secret") }
  let(:job) { Factories.job_with_run(user:, agent_provider: "muse", step_attrs: { kind: "summarize" }) }
  let(:run) { job.runs.sole }
  let(:workflow) { run.workflow }
  let(:workspace) { WorkflowWorkspace.new(workflow) }
  let(:home) { WorkflowWorkspace.agent_home_for(workflow, "muse").to_s }

  def capture_workflow_exec(tools: [])
    captured = {}
    stub_muse_processes do |request|
      next process_result(exit_status: 1) if request[:command].second == "export"

      captured.merge!(request)
      captured[:prompt] = File.read(flag_value(request[:command], "--prompt-file"))
      inventory = { servers: [ { name: "syrus-mcp-sidecar", status: "connected" } ], tools: }
      request[:on_output_line].call({ record_type: "event", payload_type: "mcp.tools", payload: inventory }.to_json)
      request[:on_output_line].call(completed_event)
      process_result
    end
    captured
  end

  def result_fixture(**overrides)
    AgentInvocation::Result.new(**{
      turns: 1,
      exit_status: 0,
      timed_out: false,
      is_error: false,
      outcome: "success",
      final_text: nil,
      session_id: "muse-session"
    }.merge(overrides))
  end

  def set_persistent_mcp_feature(enabled)
    Features::SyncFromYaml.call unless Feature.exists?(slug: "persistent_mcp_sidecar")
    Feature.find_by!(slug: "persistent_mcp_sidecar").update!(enabled:)
    Feature.clear_enabled_cache!("persistent_mcp_sidecar")
  end

  def persistent_mcp_health_url
    "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}#{PersistentMcpDaemon::HEALTH_PATH}"
  end

  around do |ex|
    old_runner = RunJob.agent_runner
    RunJob.agent_runner = nil
    old_data_root = ENV["SYRUS_DATA_ROOT"]
    data_root = Dir.mktmpdir("syrus-muse-provider")
    ENV["SYRUS_DATA_ROOT"] = data_root
    old_model = ENV.delete("SYRUS_MUSE_MODEL")
    ex.run
  ensure
    ENV["SYRUS_MUSE_MODEL"] = old_model
    RunJob.agent_runner = old_runner
    ENV["SYRUS_DATA_ROOT"] = old_data_root
    Feature.clear_enabled_cache!("persistent_mcp_sidecar")
    FileUtils.rm_rf(data_root) if data_root
  end

  it "is configured only when the Muse API key is present" do
    expect(described_class.configured_for_user?(user)).to be true

    user.update!(muse_api_key: nil)

    expect(described_class.configured_for_user?(user)).to be false
  end

  describe "model resolution" do
    # Review evidence pins the reviewer's exact model before launch, so a
    # provider with no default model fails every review it runs.
    it "resolves a default model when none is chosen" do
      expect(described_class.resolve_model(nil)).to eq(MuseInvocation::DEFAULT_MODEL)
    end

    it "takes the configured model from SYRUS_MUSE_MODEL" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SYRUS_MUSE_MODEL").and_return("muse-spark-1.3")

      expect(described_class.resolve_model(nil)).to eq("muse-spark-1.3")
    end

    it "passes the chosen model to Muse explicitly" do
      received = capture_workflow_exec

      described_class.new(run: run, workspace: workspace, parent_session_id: nil)
        .run(prompt: "review", log_sink: ->(*, **) { }, model: "muse-spark-1.3")

      expect(flag_value(received[:command], "--model")).to eq("muse-spark-1.3")
    end
  end

  it "invokes MuseInvocation with a per-workflow home and sidecar config" do
    received = capture_workflow_exec(tools: [ "syrus-mcp-sidecar.submit_summary" ])

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "muse-parent")
      .run(prompt: "summarize", log_sink: ->(*, **) { }, max_turns: 7, required_mcp_tools: %w[submit_summary])

    expect(result).to be_success
    expect(received).to include(prompt: "summarize", stdin_data: "muse-secret")
    command = received.fetch(:command)
    expect(flag_value(command, "--workspace")).to eq(workspace.path.to_s)
    expect(flag_value(command, "--session-id")).to eq("muse-parent")
    expect(flag_value(command, "--max-model-steps")).to eq("7")
    expect(flag_value(command, "--model")).to eq(MuseInvocation::DEFAULT_MODEL)
    expect(received[:env]).to include("HOME" => home)
    expect(muse_servers(home)).to include(
      "syrus-mcp-sidecar" => include(
        "command" => a_string_ending_with("/bin/syrus-mcp-sidecar"),
        "args" => [ "--run-id", run.id.to_s ],
        "env" => include("SYRUS_DATA_ROOT" => ENV.fetch("SYRUS_DATA_ROOT"))
      )
    )
  end

  it "fails the workflow when Muse omits the required summary tool" do
    capture_workflow_exec(tools: [ "syrus-mcp-sidecar.read_live_state" ])
    result = described_class.new(run:, workspace:, parent_session_id: nil)
      .run(prompt: "summarize", log_sink: ->(*, **) { }, required_mcp_tools: %w[submit_summary])

    expect(result.outcome).to eq("mcp_sidecar_failed")
  end

  it "routes stdio-only Muse through the secret-free persistent-daemon proxy when compatible" do
    set_persistent_mcp_feature(true)
    stub_request(:get, persistent_mcp_health_url).to_return(
      status: 200,
      body: { status: "ok", identity: { worker_id: "w-1" }, capabilities: [ "workflow_tools" ] }.to_json
    )
    capture_workflow_exec

    result = described_class.new(run: run, workspace: workspace, parent_session_id: nil)
      .run(prompt: "summarize", log_sink: ->(*, **) { }, max_turns: 7)

    expect(result).to be_success
    proxy_server = muse_servers(home).fetch("syrus-mcp-sidecar")
    expect(proxy_server).to include(
      "command" => a_string_ending_with("/bin/syrus-mcp-proxy"),
      "args" => []
    )
    expect(proxy_server.fetch("env")).to include(
      "SYRUS_MCP_PROXY_URL" => "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}/mcp/workflow/workflow_summary_test_plan"
    )
    token = proxy_server.dig("env", "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")
    resolved = McpInvocationContext.resolve(token, worker_id: "w-1")
    expect(resolved.tool_context.run.id).to eq(run.id)
    expect(run.step.reload.details.dig("mcp_transport", "transport")).to eq("persistent")
  end

  it "retries a context-exhausted resumed workflow as a fresh Muse session" do
    calls = []
    RunJob.agent_runner = lambda do |**options|
      calls << options
      if options[:session_id] == "muse-parent"
        result_fixture(turns: 0, exit_status: 1, is_error: true, outcome: "context_exhausted", session_id: "muse-parent")
      else
        result_fixture(session_id: options[:session_id])
      end
    end
    logs = []

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "muse-parent")
      .run(prompt: "repair the failing graders", log_sink: ->(message, **) { logs << message })

    expect(result).to be_success
    expect(calls.first[:session_id]).to eq("muse-parent")
    expect(result.session_id).to be_present
    expect(result.session_id).not_to eq("muse-parent")
    expect(calls.last[:session_id]).to eq(result.session_id)
    expect(calls).to all(include(model: MuseInvocation::DEFAULT_MODEL, prompt: "repair the failing graders"))
    expect(logs).to include(a_string_including("exhausted its context window", "fresh session"))
  end

  it "does not retry when only the failure text mentions context" do
    failure = result_fixture(exit_status: 1, is_error: true, outcome: "run_failed", final_text: "prompt is too long, context window exhausted")
    responses = [ failure, result_fixture ].each
    RunJob.agent_runner = ->(**) { responses.next }

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "muse-parent")
      .run(prompt: "repair", log_sink: ->(*, **) { })

    expect(result.outcome).to eq("run_failed")
  end

  it "does not retry a non-context Muse workflow failure" do
    failure = result_fixture(exit_status: 1, is_error: true, outcome: "tool_failed", final_text: "A tool failed")
    responses = [ failure, result_fixture ].each
    RunJob.agent_runner = ->(**) { responses.next }

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "muse-parent")
      .run(prompt: "repair", log_sink: ->(*, **) { })

    expect(result.is_error).to be true
    expect(result.outcome).to eq("tool_failed")
  end

  describe ".invoke_one_shot with a routed provider account" do
    let(:routed) { muse_account(user:, api_key: "routed-secret") }

    it "uses the routed account credentials instead of the user's default" do
      received = nil
      runner = lambda do |**options|
        received = options
        result_fixture
      end

      Dir.mktmpdir do |dir|
        result = described_class.invoke_one_shot(
          workspace_path: dir, user: user, runner: runner, scope: "chat_title", prompt: "p",
          log_sink: ->(*, **) { }, timeout: 5, max_turns: 1, provider_account: routed
        )
        expect(result).to be_success
        expect(received[:api_key]).to eq("routed-secret")
      end
    end
  end
end
