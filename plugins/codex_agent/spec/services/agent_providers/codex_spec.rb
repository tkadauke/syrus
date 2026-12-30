require "rails_helper"
require "tmpdir"

RSpec.describe AgentProviders::Codex do
  describe "plugin interface" do
    it "includes Syrus::Plugin::AgentProvider" do
      expect(described_class).to include(Syrus::Plugin::AgentProvider)
    end

    it "has provider_key 'codex'" do
      expect(described_class.provider_key).to eq("codex")
    end

    it "has display_name 'Codex'" do
      expect(described_class.display_name).to eq("Codex")
    end

    it "reports available?" do
      expect(described_class.available?).to eq(true)
    end

    it "provider_key matches provider for backward compat" do
      expect(described_class.provider_key).to eq(described_class.provider)
    end
  end

  describe ".available_models" do
    it "returns a non-empty catalog of ModelInfo entries" do
      models = described_class.available_models

      expect(models).not_to be_empty
      expect(models).to all(be_a(Syrus::Host::AgentProvider::ModelInfo))
      expect(models.map(&:id)).to include("gpt-5.5")
      expect(models.map(&:cost_tier)).to all(be_present)
      expect(models.map(&:context_window)).to all(be_present)
    end

    # ProviderRoutingRule validates a candidate's model against this catalog,
    # so a model missing from here cannot be configured even when the account
    # accepts it.
    it "lists the account's current top model so a rule can pin it" do
      expect(described_class.available_models.map(&:id)).to include("gpt-6.3-astra")
    end
  end

  # Regression: Syrus pinned its own default Codex model, ChatGPT sign-in
  # retired it, and every Codex chat and Run failed until a deploy.
  describe ".default_model" do
    it "pins no model unless the operator configures one, so Codex runs the account's default" do
      ENV.delete("SYRUS_CODEX_MODEL")
      expect(described_class.default_model).to be_nil
      expect(described_class.resolve_model(nil)).to be_nil
    end

    it "pins the instance-wide model the operator configured" do
      ENV["SYRUS_CODEX_MODEL"] = "gpt-6.2-sol"
      expect(described_class.resolve_model(nil)).to eq("gpt-6.2-sol")
    end
  end

  it "resolves its configured default model for immutable provenance" do
    ENV["SYRUS_CODEX_MODEL"] = "gpt-configured"

    expect(described_class.resolve_model(nil)).to eq("gpt-configured")
  end

  describe ".refresh_stale_usage!" do
    let(:usage_url) { CodexUsageProbe::CHATGPT_USAGE_URL }
    let(:user) { Factories.user(codex_auth_mode: "chatgpt_login", codex_auth_json: Factories.codex_auth_json) }

    it "refreshes when the user is on chatgpt_login and the probe is stale" do
      user.update!(codex_usage_observed_at: 1.hour.ago)
      stub_request(:get, usage_url).to_return(
        body: { rate_limit: { primary_window: { used_percent: 25, limit_window_seconds: 18_000 } } }.to_json
      )

      described_class.refresh_stale_usage!(user: user)

      expect(user.reload.codex_usage_snapshot).to include("remaining_percent" => 75.0)
    end

    it "does not refresh when the probe is not stale" do
      user.update!(codex_usage_observed_at: Time.current)

      expect { described_class.refresh_stale_usage!(user: user) }.not_to change { user.reload.codex_usage_observed_at }
      expect(a_request(:get, usage_url)).not_to have_been_made
    end

    it "does not refresh when the user is on api_key auth" do
      user.update!(codex_auth_mode: "api_key", codex_api_key: "sk-test")

      expect { described_class.refresh_stale_usage!(user: user) }.not_to change { user.reload.codex_usage_observed_at }
      expect(a_request(:get, usage_url)).not_to have_been_made
    end
  end

  let(:user) { Factories.user(codex_api_key: "sk-test") }
  let(:job) { Factories.job_with_run(user: user, agent_provider: "codex") }
  let(:run) { job.runs.first }
  let(:workflow) { run.workflow }
  let(:workspace) { WorkflowWorkspace.new(workflow) }

  def adapter(parent_session_id: "codex-thread")
    described_class.new(run: run, workspace: workspace, parent_session_id: parent_session_id)
  end

  # MySQL lets the same connection acquire a named lock recursively.
  # Track outstanding acquisitions so re-entry cannot mask a missing release.
  def simulate_refresh_lock(account, busy: false)
    connection = ActiveRecord::Base.connection
    lock = connection.quote(CodexAuth.refresh_lock_name(user, account))
    depth = nil
    allow(connection).to receive(:adapter_name).and_return("Mysql2")
    allow(connection).to receive(:select_value).and_wrap_original do |original, sql, *args, **kwargs|
      if sql.to_s.include?("GET_LOCK(#{lock},")
        next 0 if busy

        depth = depth.to_i + 1
        1
      elsif sql.to_s.include?("RELEASE_LOCK(#{lock})")
        depth -= 1
        1
      else
        original.call(sql, *args, **kwargs)
      end
    end
    -> { depth }
  end

  around do |ex|
    old_model = ENV.delete("SYRUS_CODEX_MODEL")
    old_runner = RunJob.agent_runner
    old_data_root = ENV["SYRUS_DATA_ROOT"]
    data_root = Dir.mktmpdir("syrus-codex-provider")
    ENV["SYRUS_DATA_ROOT"] = data_root
    ex.run
  ensure
    ENV["SYRUS_CODEX_MODEL"] = old_model
    RunJob.agent_runner = old_runner
    ENV["SYRUS_DATA_ROOT"] = old_data_root
    FileUtils.rm_rf(data_root) if data_root
  end

  describe "#run" do
    it "raises a configuration error when the Codex API key is missing" do
      user.update!(codex_api_key: nil)

      expect {
        adapter.run(prompt: "do it", log_sink: ->(*, **) { })
      }.to raise_error(CodexAuth::Error)
    end

    it "invokes CodexInvocation with sidecar config and captured resume transcript" do
      source_run = Factories.run(
        job: job, step: run.step, trigger_kind: "initial", state: "failed",
        started_at: 1.minute.ago, finished_at: Time.current
      )
      source_run.create_provider_session!(
        provider: "codex", session_id: "codex-thread", transcript_jsonl: "{\"type\":\"session_meta\"}\n"
      )
      received = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: "new-thread")
      }

      result = adapter.run(prompt: "resume", log_sink: ->(*, **) { })

      expect(result).to be_success
      expect(received).to include(
        workspace_path: workspace.path.to_s,
        prompt: "resume",
        api_key: "sk-test",
        codex_home: WorkflowWorkspace.agent_home_for(workflow, "codex").to_s,
        resume_session_id: "codex-thread"
      )
      expect(received[:resume_transcript_jsonl]).to include("session_meta")
      expect(received[:mcp_server]).to include(
        command: a_string_ending_with("/bin/syrus-mcp-sidecar"),
        args: [ "--run-id", run.id.to_s ]
      )
    end

    it "forwards explicit model and effort_level through to CodexInvocation" do
      received = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: "new-thread")
      }

      adapter.run(prompt: "do it", log_sink: ->(*, **) { }, model: "gpt-5.2-codex", effort_level: "high")

      expect(received[:model]).to eq("gpt-5.2-codex")
      expect(received[:effort_level]).to eq("high")
    end

    it "passes no model and no effort flag when neither is given, so Codex uses the account's default" do
      received = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: "new-thread")
      }

      adapter.run(prompt: "do it", log_sink: ->(*, **) { })

      expect(received[:model]).to be_nil
      expect(received[:effort_level]).to be_nil
    end

    it "launches the sidecar for non-implement steps too" do
      review_run = Factories.job_with_run(user: user, agent_provider: "codex", step_attrs: { kind: "adversarial_review" }).runs.first
      review_adapter = described_class.new(run: review_run, workspace: WorkflowWorkspace.new(review_run.workflow), parent_session_id: nil)
      received = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: "new-thread")
      }

      result = review_adapter.run(prompt: "review the diff", log_sink: ->(*, **) { })

      expect(result).to be_success
      expect(received[:mcp_server]).to include(
        command: a_string_ending_with("/bin/syrus-mcp-sidecar"),
        args: [ "--run-id", review_run.id.to_s ]
      )
    end

    it "writes ChatGPT auth.json and invokes Codex without CODEX_API_KEY" do
      user.update!(codex_auth_mode: "chatgpt_login",
                   codex_auth_json: Factories.codex_auth_json(access_token: "access-token"))
      lock_depth = simulate_refresh_lock(user.default_provider_account("codex"))
      received = nil
      stub_request(:get, CodexUsageProbe::CHATGPT_USAGE_URL).to_return(status: 429)
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        expect(lock_depth.call).to eq(0), "Codex must acquire and release the refresh lock before starting the runner"
        expect(JSON.parse(File.read(File.join(kwargs.fetch(:codex_home), "auth.json"))).dig("tokens", "access_token")).to eq("access-token")
        File.write(File.join(kwargs.fetch(:codex_home), "auth.json"),
                   Factories.codex_auth_json(access_token: "refreshed-token"))
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: "new-thread")
      }

      result = adapter(parent_session_id: nil).run(prompt: "do it", log_sink: ->(*, **) { })

      expect(result).to be_success
      expect(received[:api_key]).to be_nil
      auth_path = File.join(WorkflowWorkspace.agent_home_for(workflow, "codex"), "auth.json")
      expect(JSON.parse(File.read(auth_path))["tokens"]["access_token"]).to eq("refreshed-token")
      expect(user.reload.codex_auth_json).to include("refreshed-token")
    end
  end

  describe "MCP transport selection" do
    def set_feature(enabled)
      Feature.find_or_create_by!(slug: "persistent_mcp_sidecar") do |feature|
        feature.category = "Labs"
        feature.name = "Persistent MCP sidecar"
      end.update!(enabled: enabled)
      Feature.clear_enabled_cache!("persistent_mcp_sidecar")
    end

    def health_url
      "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}#{PersistentMcpDaemon::HEALTH_PATH}"
    end

    after { Feature.clear_enabled_cache!("persistent_mcp_sidecar") }

    it "routes stdio-only Codex through the secret-free persistent-daemon proxy when compatible" do
      set_feature(true)
      stub_request(:get, health_url).to_return(
        status: 200,
        body: { status: "ok", identity: { worker_id: "w-1" }, capabilities: [ "workflow_tools" ] }.to_json
      )
      received = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: nil)
      }

      result = adapter.run(prompt: "do it", log_sink: ->(*, **) { })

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
      details = run.step.reload.details["mcp_transport"]
      expect(details["transport"]).to eq("persistent")
      expect(details["reason"]).to be_nil
      expect(run.job_logs.pluck(:chunk).join("\n")).to include(
        "[mcp_transport] transport=persistent daemon_worker_id=w-1"
      )
    end

    it "records no diagnostics when the feature is disabled" do
      set_feature(false)
      RunJob.agent_runner = ->(**kwargs) {
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: nil)
      }

      adapter.run(prompt: "do it", log_sink: ->(*, **) { })

      expect(run.step.reload.details).not_to have_key("mcp_transport")
    end
  end

  describe "#run_once" do
    it "invokes Codex in a tmpdir without MCP or resume state" do
      received = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: '{"title":"x","body":"y"}',
                                    session_id: nil)
      }

      result = adapter.run_once(prompt: "summarize",
                                log_sink: ->(*, **) { },
                                timeout: 9,
                                max_turns: 1)

      expect(result).to be_success
      expect(received[:workspace_path]).to start_with(Dir.tmpdir)
      expect(received).to include(
        prompt: "summarize",
        api_key: "sk-test",
        timeout: 9,
        mcp_server: nil,
        resume_session_id: nil,
        resume_transcript_jsonl: nil
      )
    end
  end

  describe "#record_result!" do
    it "persists generic metadata and delegates transcript capture" do
      messages = []
      result = AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "codex-thread",
        transcript_jsonl: "{\"type\":\"session_meta\"}\n"
      )

      adapter.record_result!(result, log: ->(message) { messages << message })

      expect(run.reload.agent_turns).to eq(1)
      expect(run.agent_outcome).to eq("success")
      expect(run.provider_session.provider).to eq("codex")
      expect(run.provider_session.session_id).to eq("codex-thread")
      expect(messages.join("\n")).to include("captured codex codex-thread")
    end
  end

  describe ".invoke_one_shot with a routed provider account" do
    it "prepares auth from the routed account" do
      routed = user.provider_accounts.create!(
        provider_key: "codex", authentication_kind: "api_key",
        credential_payload: { "codex_auth_mode" => "api_key", "codex_api_key" => "sk-routed" }, position: 1
      )
      runner = ->(api_key:, **) { api_key }

      Dir.mktmpdir do |dir|
        result = described_class.invoke_one_shot(
          workspace_path: dir, user: user, runner: runner, scope: "chat_title", prompt: "p",
          log_sink: ->(*, **) { }, timeout: 5, max_turns: 1, provider_account: routed
        )
        expect(result).to eq("sk-routed")
      end
    end

    it "blocks the one-shot runner when the routed account's refresh lock is busy" do
      routed = user.provider_accounts.create!(
        provider_key: "codex", authentication_kind: "chatgpt_login", position: 1,
        credential_payload: { "codex_auth_mode" => "chatgpt_login", "codex_auth_json" => Factories.codex_auth_json }
      )
      simulate_refresh_lock(routed, busy: true)

      expect {
        described_class.invoke_one_shot(
          workspace_path: Dir.tmpdir, user: user, runner: ->(**) { raise "ran without the refresh lock" },
          scope: "chat_title", prompt: "p", log_sink: ->(*, **) { }, timeout: 5, max_turns: 1, provider_account: routed
        )
      }.to raise_error(CodexAuth::Error) { |error| expect(error.problem_code).to eq("codex_login_refresh_busy") }
    end
  end
end
