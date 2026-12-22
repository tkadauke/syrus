require "rails_helper"
require "tmpdir"

RSpec.describe AgentProviders::Agy do
  describe "plugin interface" do
    it "includes Syrus::Plugin::AgentProvider" do
      expect(described_class).to include(Syrus::Plugin::AgentProvider)
    end

    it "has provider_key 'agy'" do
      expect(described_class.provider_key).to eq("agy")
    end

    it "has display_name 'Antigravity'" do
      expect(described_class.display_name).to eq("Antigravity")
    end

    it "reports available?" do
      expect(described_class.available?).to eq(true)
    end

    it "provider_key matches provider for backward compat" do
      expect(described_class.provider_key).to eq(described_class.provider)
    end

    it "formats MCP tool labels for Antigravity" do
      expect(described_class.mcp_tool_name("submit_summary", server_name: "syrus-mcp-sidecar"))
        .to eq("mcp(syrus-mcp-sidecar/submit_summary)")
    end
  end

  describe ".available_models" do
    it "returns a non-empty catalog of ModelInfo entries" do
      models = described_class.available_models

      expect(models).not_to be_empty
      expect(models).to all(be_a(Syrus::Host::AgentProvider::ModelInfo))
      expect(models.map(&:cost_tier)).to all(be_present)
      expect(models.map(&:context_window)).to all(be_present)
    end
  end

  it "resolves its configured default model for immutable provenance" do
    allow(AgyInvocation).to receive(:configured_model).and_return("gemini-configured")

    expect(described_class.resolve_model(nil)).to eq("gemini-configured")
  end

  let(:user) { Factories.user(gemini_api_key: "AIza-test") }
  let(:job) { Factories.job(user: user) }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }
  let(:step) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let(:run) { Run.create!(job: job, step: step, trigger_kind: "initial") }
  let(:workspace) { instance_double(WorkflowWorkspace, path: "/tmp/worktree") }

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
    data_root = Dir.mktmpdir("syrus-agy-provider")
    ENV["SYRUS_DATA_ROOT"] = data_root
    ex.run
  ensure
    RunJob.agent_runner = old_runner
    ENV["SYRUS_DATA_ROOT"] = old_data_root
    Feature.clear_enabled_cache!("persistent_mcp_sidecar")
    FileUtils.rm_rf(data_root) if data_root
  end

  it "invokes AgyInvocation with an isolated workflow provider home" do
    received = nil
    RunJob.agent_runner = ->(**kwargs) {
      received = kwargs
      AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "agy-session"
      )
    }

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "parent-1")
                            .run(prompt: "do it", log_sink: ->(*, **) { })

    expect(result).to be_success
    expect(received).to include(
      workspace_path: "/tmp/worktree",
      prompt: "do it",
      api_key: "AIza-test",
      mcp_server: hash_including(
        command: a_string_ending_with("/bin/syrus-mcp-sidecar"),
        args: [ "--run-id", run.id.to_s ]
      ),
      required_mcp_tools: [],
      resume_session_id: "parent-1"
    )
    expect(received[:agy_home]).to eq(WorkflowWorkspace.agent_home_for(workflow, "agy").to_s)
  end

  it "routes stdio-only Antigravity through the secret-free persistent-daemon proxy when compatible" do
    set_persistent_mcp_feature(true)
    stub_request(:get, persistent_mcp_health_url).to_return(
      status: 200,
      body: { status: "ok", identity: { worker_id: "w-1" }, capabilities: [ "workflow_tools" ] }.to_json
    )
    received = nil
    RunJob.agent_runner = ->(**kwargs) {
      received = kwargs
      AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "agy-session"
      )
    }

    result = described_class.new(run: run, workspace: workspace, parent_session_id: nil)
                            .run(prompt: "do it", log_sink: ->(*, **) { })

    expect(result).to be_success
    expect(received[:mcp_server]).to include(
      command: a_string_ending_with("/bin/syrus-mcp-proxy"),
      args: []
    )
    expect(received.dig(:mcp_server, :env)).to include(
      "SYRUS_MCP_PROXY_URL" => "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}/mcp/workflow/workflow_implement"
    )
    token = received.dig(:mcp_server, :env, "SYRUS_MCP_PROXY_INVOCATION_CONTEXT")
    resolved = McpInvocationContext.resolve(token, worker_id: "w-1")
    expect(resolved.tool_context.run.id).to eq(run.id)
    expect(run.step.reload.details.dig("mcp_transport", "transport")).to eq("persistent")
  end

  it "forwards explicit model and effort_level through to AgyInvocation" do
    received = nil
    RunJob.agent_runner = ->(**kwargs) {
      received = kwargs
      AgentInvocation::Result.new(
        turns: 1, exit_status: 0, timed_out: false, is_error: false,
        outcome: "success", final_text: nil, session_id: "agy-session"
      )
    }

    described_class.new(run: run, workspace: workspace, parent_session_id: "parent-1")
                   .run(prompt: "do it", log_sink: ->(*, **) { }, model: "gemini-3-pro", effort_level: "high")

    expect(received[:model]).to eq("gemini-3-pro")
    expect(received[:effort_level]).to eq("high")
  end

  it "passes nil model and effort_level by default, preserving current behavior" do
    received = nil
    RunJob.agent_runner = ->(**kwargs) {
      received = kwargs
      AgentInvocation::Result.new(
        turns: 1, exit_status: 0, timed_out: false, is_error: false,
        outcome: "success", final_text: nil, session_id: "agy-session"
      )
    }

    described_class.new(run: run, workspace: workspace, parent_session_id: "parent-1")
                   .run(prompt: "do it", log_sink: ->(*, **) { })

    expect(received[:model]).to be_nil
    expect(received[:effort_level]).to be_nil
  end

  it "prefers explicit model/effort_level over the SYRUS_AGY_MODEL/SYRUS_AGY_EFFORT env fallback" do
    old_model_env = ENV["SYRUS_AGY_MODEL"]
    old_effort_env = ENV["SYRUS_AGY_EFFORT"]
    ENV["SYRUS_AGY_MODEL"] = "gemini-2.5-flash"
    ENV["SYRUS_AGY_EFFORT"] = "medium"
    received = nil
    RunJob.agent_runner = ->(**kwargs) {
      received = kwargs
      AgentInvocation::Result.new(
        turns: 1, exit_status: 0, timed_out: false, is_error: false,
        outcome: "success", final_text: nil, session_id: "agy-session"
      )
    }

    described_class.new(run: run, workspace: workspace, parent_session_id: "parent-1")
                   .run(prompt: "do it", log_sink: ->(*, **) { }, model: "gemini-3-pro", effort_level: "high")

    expect(received[:model]).to eq("gemini-3-pro")
    expect(received[:effort_level]).to eq("high")
  ensure
    ENV["SYRUS_AGY_MODEL"] = old_model_env
    ENV["SYRUS_AGY_EFFORT"] = old_effort_env
  end

  it "falls back to the SYRUS_AGY_MODEL/SYRUS_AGY_EFFORT env vars when no explicit model/effort_level is given" do
    old_model_env = ENV["SYRUS_AGY_MODEL"]
    old_effort_env = ENV["SYRUS_AGY_EFFORT"]
    ENV["SYRUS_AGY_MODEL"] = "gemini-2.5-flash"
    ENV["SYRUS_AGY_EFFORT"] = "medium"
    received = nil
    RunJob.agent_runner = ->(**kwargs) {
      received = kwargs
      AgentInvocation::Result.new(
        turns: 1, exit_status: 0, timed_out: false, is_error: false,
        outcome: "success", final_text: nil, session_id: "agy-session"
      )
    }

    described_class.new(run: run, workspace: workspace, parent_session_id: "parent-1")
                   .run(prompt: "do it", log_sink: ->(*, **) { })

    expect(received[:model]).to eq("gemini-2.5-flash")
    expect(received[:effort_level]).to eq("medium")
  ensure
    ENV["SYRUS_AGY_MODEL"] = old_model_env
    ENV["SYRUS_AGY_EFFORT"] = old_effort_env
  end

  it "raises a configuration error when the Gemini API key is missing" do
    user.update!(gemini_api_key: nil)

    expect {
      described_class.new(run: run, workspace: workspace, parent_session_id: nil)
                     .run(prompt: "do it", log_sink: ->(*, **) { })
    }.to raise_error(AgentProviders::ConfigurationError, /Gemini API key/)
  end

  it "passes captured parent transcript JSONL for workflow resume" do
    source_run = Run.create!(job: job, step: step, trigger_kind: "initial",
                             state: "failed",
                             started_at: 1.minute.ago,
                             finished_at: Time.current)
    ProviderSession.create!(resumable: source_run,
                            provider: "agy",
                            session_id: "parent-1",
                            transcript_jsonl: "{\"event\":\"init\"}\n")
    received = nil
    RunJob.agent_runner = ->(**kwargs) {
      received = kwargs
      AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "agy-session"
      )
    }

    result = described_class.new(run: run, workspace: workspace, parent_session_id: "parent-1")
                            .run(prompt: "resume", log_sink: ->(*, **) { })

    expect(result).to be_success
    expect(received[:resume_session_id]).to eq("parent-1")
    expect(received[:resume_transcript_jsonl]).to include("\"event\":\"init\"")
  end

  it "launches the sidecar for non-implement steps too" do
    review_step = Step.create!(workflow: workflow, kind: "adversarial_review", position: 99)
    review_run = review_step.runs.create!(job: job, trigger_kind: run.trigger_kind, agent_provider: "agy")
    received = nil
    RunJob.agent_runner = ->(**kwargs) {
      received = kwargs
      AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "agy-session"
      )
    }

    result = described_class.new(run: review_run, workspace: workspace, parent_session_id: nil)
                            .run(prompt: "review", log_sink: ->(*, **) { })

    expect(result).to be_success
    expect(received[:mcp_server]).to include(
      command: a_string_ending_with("/bin/syrus-mcp-sidecar"),
      args: [ "--run-id", review_run.id.to_s ]
    )
  end

  it "persists live_session_id on the Run when the init callback fires" do
    RunJob.agent_runner = ->(**kwargs) {
      kwargs[:on_session_id].call("agy-live-1")
      AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "agy-live-1"
      )
    }

    described_class.new(run: run, workspace: workspace, parent_session_id: nil)
                   .run(prompt: "do it", log_sink: ->(*, **) { })

    expect(run.reload.live_session_id).to eq("agy-live-1")
  end

  describe "#session_capture" do
    it "reads Antigravity's canonical JSONL path when the invocation result omitted transcript data" do
      Dir.mktmpdir do |home|
        allow(WorkflowWorkspace).to receive(:agent_home_for).with(workflow, "agy").and_return(home)
        path = AgyAgent::SessionPaths.canonical_path_for(
          home: home,
          cwd: workspace.path,
          session_id: "S-captured"
        )
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "{\"event\":\"init\"}\n")
        result = AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                             is_error: false, outcome: "success",
                                             final_text: nil, session_id: "S-captured")

        capture = described_class.new(run: run, workspace: workspace, parent_session_id: nil)
                              .session_capture(result)

        expect(capture.provider).to eq("agy")
        expect(capture.session_id).to eq("S-captured")
        expect(capture.transcript_jsonl).to include("init")
        expect(capture.missing_message).to be_nil
      end
    end

    it "returns clear diagnostics when the captured session id is unsafe" do
      result = AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                           is_error: false, outcome: "success",
                                           final_text: nil, session_id: "../outside")

      capture = described_class.new(run: run, workspace: workspace, parent_session_id: nil)
                            .session_capture(result)

      expect(capture.provider).to eq("agy")
      expect(capture.session_id).to eq("../outside")
      expect(capture.transcript_jsonl).to be_nil
      expect(capture.missing_message).to include("invalid Antigravity session id")
    end
  end

  describe ".invoke_one_shot with a routed provider account" do
    let(:routed) do
      ProviderAccount.create!(
        user: user, provider_key: "agy", authentication_kind: "api_key",
        credential_payload: { "gemini_api_key" => "routed-secret" }, position: 1
      )
    end

    it "uses the routed account credentials instead of the user's default" do
      invocation = double(:invocation, run: :ran)
      expect(AgyInvocation).to receive(:new).with(anything, hash_including(api_key: "routed-secret")).and_return(invocation)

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
