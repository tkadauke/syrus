require "rails_helper"
require "tmpdir"

RSpec.describe AgentProviders::Muse do
  before do
    PluginRecord.find_or_create_by!(name: "muse_agent").update!(enabled: true, default_enabled: false, disableable: true)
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
  let(:job) { Factories.job(user: user, agent_provider: "muse") }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial", agent_provider: "muse") }
  let(:step) { Step.create!(workflow: workflow, kind: "summarize", position: 0) }
  let(:run) { Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: "muse") }
  let(:workspace) { instance_double(WorkflowWorkspace, path: "/tmp/worktree") }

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
    Feature.find_or_create_by!(slug: "persistent_mcp_sidecar") do |feature|
      feature.category = "Labs"
      feature.name = "Persistent MCP sidecar"
    end.update!(enabled: enabled)
    Feature.clear_enabled_cache!("persistent_mcp_sidecar")
  end

  def persistent_mcp_health_url
    "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}#{PersistentMcpDaemon::HEALTH_PATH}"
  end

  around do |ex|
    old_runner = RunJob.agent_runner
    old_data_root = ENV["SYRUS_DATA_ROOT"]
    data_root = Dir.mktmpdir("syrus-muse-provider")
    ENV["SYRUS_DATA_ROOT"] = data_root
    ex.run
  ensure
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
      received = nil
      allow(MuseInvocation).to receive(:new) do |_workspace_path, **kwargs|
        received = kwargs
        instance_double(MuseInvocation, run: result_fixture)
      end

      described_class.new(run: run, workspace: workspace, parent_session_id: nil)
        .run(prompt: "review", log_sink: ->(*, **) { }, model: "muse-spark-1.3")

      expect(received[:model]).to eq("muse-spark-1.3")
    end
  end

  it "invokes MuseInvocation with a per-workflow home and sidecar config" do
    received = nil
    invocation = instance_double(MuseInvocation, run: result_fixture)
    allow(MuseInvocation).to receive(:new) do |workspace_path, **kwargs|
      received = kwargs.merge(workspace_path: workspace_path)
      invocation
    end

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "muse-parent")
      .run(prompt: "summarize", log_sink: ->(*, **) { }, max_turns: 7, required_mcp_tools: %w[submit_summary])

    expect(result).to be_success
    expect(received).to include(
      workspace_path: "/tmp/worktree",
      prompt: "summarize",
      api_key: "muse-secret",
      session_id: "muse-parent",
      max_model_steps: 7,
      model: MuseInvocation::DEFAULT_MODEL,
      required_mcp_tools: %w[submit_summary]
    )
    expect(received[:muse_home].to_s).to eq(WorkflowWorkspace.agent_home_for(workflow, "muse").to_s)
    expect(received[:mcp_server]).to include(
      "syrus-mcp-sidecar" => include(
        command: a_string_ending_with("/bin/syrus-mcp-sidecar"),
        args: [ "--run-id", run.id.to_s ],
        env: include("SYRUS_DATA_ROOT" => ENV.fetch("SYRUS_DATA_ROOT"))
      )
    )
  end

  it "routes stdio-only Muse through the secret-free persistent-daemon proxy when compatible" do
    set_persistent_mcp_feature(true)
    stub_request(:get, persistent_mcp_health_url).to_return(
      status: 200,
      body: { status: "ok", identity: { worker_id: "w-1" }, capabilities: [ "workflow_tools" ] }.to_json
    )
    received = nil
    invocation = instance_double(MuseInvocation, run: result_fixture)
    allow(MuseInvocation).to receive(:new) do |workspace_path, **kwargs|
      received = kwargs.merge(workspace_path: workspace_path)
      invocation
    end

    result = described_class.new(run: run, workspace: workspace, parent_session_id: nil)
      .run(prompt: "summarize", log_sink: ->(*, **) { }, max_turns: 7)

    expect(result).to be_success
    proxy_server = received.dig(:mcp_server, "syrus-mcp-sidecar")
    expect(proxy_server).to include(
      command: a_string_ending_with("/bin/syrus-mcp-proxy"),
      args: []
    )
    expect(proxy_server[:env]).to include(
      "SYRUS_MCP_PROXY_URL" => "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}/mcp/workflow/workflow_summary_test_plan"
    )
    token = proxy_server.dig(:env, "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")
    resolved = McpInvocationContext.resolve(token, worker_id: "w-1")
    expect(resolved.tool_context.run.id).to eq(run.id)
    expect(run.step.reload.details.dig("mcp_transport", "transport")).to eq("persistent")
  end

  it "retries a context-exhausted resumed workflow as a fresh Muse session" do
    calls = []
    results = [
      result_fixture(
        turns: 0,
        exit_status: 1,
        is_error: true,
        outcome: "context_exhausted",
        final_text: "The maximum context length was exceeded",
        session_id: "muse-parent"
      ),
      result_fixture(session_id: "muse-fresh")
    ]
    allow(MuseInvocation).to receive(:new) do |workspace_path, **kwargs|
      calls << [ workspace_path, kwargs ]
      instance_double(MuseInvocation, run: results.shift)
    end
    logs = []

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "muse-parent")
      .run(prompt: "repair the failing graders", log_sink: ->(message, **) { logs << message })

    expect(result).to be_success
    expect(calls.map { |_path, kwargs| kwargs[:session_id] }).to eq([ "muse-parent", nil ])
    expect(calls.map { |_path, kwargs| kwargs[:model] }).to eq([ MuseInvocation::DEFAULT_MODEL, MuseInvocation::DEFAULT_MODEL ])
    expect(calls.map { |_path, kwargs| kwargs[:prompt] }).to eq([ "repair the failing graders", "repair the failing graders" ])
    expect(logs).to include(a_string_including("exhausted its context window", "fresh session"))
  end

  it "does not retry when only the failure text mentions context" do
    invocation = instance_double(
      MuseInvocation,
      run: result_fixture(exit_status: 1, is_error: true, outcome: "run_failed", final_text: "prompt is too long, context window exhausted")
    )
    expect(MuseInvocation).to receive(:new).once.and_return(invocation)

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "muse-parent")
      .run(prompt: "repair", log_sink: ->(*, **) { })

    expect(result.outcome).to eq("run_failed")
  end

  it "does not retry a non-context Muse workflow failure" do
    invocation = instance_double(
      MuseInvocation,
      run: result_fixture(exit_status: 1, is_error: true, outcome: "tool_failed", final_text: "A tool failed")
    )
    expect(MuseInvocation).to receive(:new).once.and_return(invocation)

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "muse-parent")
      .run(prompt: "repair", log_sink: ->(*, **) { })

    expect(result.is_error).to be true
    expect(result.outcome).to eq("tool_failed")
  end

  describe ".invoke_one_shot with a routed provider account" do
    let(:routed) do
      ProviderAccount.create!(
        user: user, provider_key: "muse", authentication_kind: "api_key",
        credential_payload: { "muse_api_key" => "routed-secret" }, position: 1
      )
    end

    it "uses the routed account credentials instead of the user's default" do
      invocation = double(:invocation, run: :ran)
      expect(MuseInvocation).to receive(:new).with(anything, hash_including(api_key: "routed-secret")).and_return(invocation)

      Dir.mktmpdir do |dir|
        result = described_class.invoke_one_shot(
          workspace_path: dir, user: user, runner: nil, scope: "chat_title", prompt: "p",
          log_sink: ->(*, **) { }, timeout: 5, max_turns: 1, provider_account: routed
        )
        expect(result).to eq(:ran)
      end
    end
  end
end
