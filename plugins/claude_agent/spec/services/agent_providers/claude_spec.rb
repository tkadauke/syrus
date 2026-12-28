require "rails_helper"
require "tmpdir"

RSpec.describe AgentProviders::Claude do
  describe "plugin interface" do
    it "includes Syrus::Plugin::AgentProvider" do
      expect(described_class).to include(Syrus::Plugin::AgentProvider)
    end

    it "has provider_key 'claude'" do
      expect(described_class.provider_key).to eq("claude")
    end

    it "has display_name 'Claude Code'" do
      expect(described_class.display_name).to eq("Claude Code")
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
      expect(models.map(&:id)).to include("claude-opus-4-7", "claude-sonnet-4-6", "claude-haiku-4-5-20251001")
      expect(models.map(&:cost_tier)).to all(be_present)
      expect(models.map(&:context_window)).to all(be_present)
    end
  end

  # Regression: reviews with no pinned model ran on a hard-coded, older
  # model instead of the account's default.
  it "pins no model of its own, so the CLI runs the account's default" do
    expect(described_class.resolve_model(nil)).to be_nil
    expect(described_class.resolve_model("claude-opus-4-7")).to eq("claude-opus-4-7")
  end

  describe ".refresh_stale_usage!" do
    it "refreshes when the user has a Claude token and the probe is stale" do
      user = Factories.user(claude_oauth_token: "oat-test")
      account = user.default_provider_account("claude")
      allow(ClaudeUsageProbe).to receive(:stale?).with(user, provider_account: account, now: anything).and_return(true)
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      described_class.refresh_stale_usage!(user: user)

      expect(ClaudeUsageProbe).to have_received(:refresh_for).with(user: user, provider_account: account)
    end

    it "does not refresh when the probe is not stale" do
      user = Factories.user(claude_oauth_token: "oat-test")
      allow(ClaudeUsageProbe).to receive(:stale?).and_return(false)
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      described_class.refresh_stale_usage!(user: user)

      expect(ClaudeUsageProbe).not_to have_received(:refresh_for)
    end

    it "does not refresh when the user has no Claude token" do
      user = Factories.user(claude_oauth_token: nil)
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      described_class.refresh_stale_usage!(user: user)

      expect(ClaudeUsageProbe).not_to have_received(:refresh_for)
    end
  end

  let(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let(:job) { Factories.job(user: user) }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }
  let(:step) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let(:run) { Run.create!(job: job, step: step, trigger_kind: "initial") }
  let(:workspace) { instance_double(WorkflowWorkspace, path: "/tmp/worktree") }

  def adapter(parent_session_id: "S-parent")
    described_class.new(run: run, workspace: workspace, parent_session_id: parent_session_id)
  end

  around do |ex|
    old_runner = RunJob.agent_runner
    ex.run
  ensure
    RunJob.agent_runner = old_runner
  end

  describe "#run" do
    around do |ex|
      stash = {
        "RAILS_ENV" => "production",
        "RAILS_MASTER_KEY" => "deadbeef",
        "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY" => "primary",
        "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY" => "deterministic",
        "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT" => "salt",
        "SECRET_KEY_BASE" => "secretsecret",
        "RAILS_LOG_LEVEL" => "info",
        "DATABASE_URL" => "sqlite3:///home/rails/.syrus/db/production.sqlite3",
        "DB_HOST" => "syrus-mysql",
        "SYRUS_DATABASE_PASSWORD" => "swordfish",
        "SYRUS_SQLITE" => "1",
        "SYRUS_DATA_ROOT" => "/home/rails/.syrus",
        "BUNDLE_PATH" => "/usr/local/bundle",
        "PATH" => "/opt/ruby/bin:/usr/local/bin:/usr/bin:/bin",
        "GEM_HOME" => "/usr/local/bundle",
        "GEM_PATH" => "/usr/local/bundle",
        "BUNDLE_DEPLOYMENT" => "1",
        "BUNDLE_WITHOUT" => "development:test",
        "TZ" => "America/New_York",
        "SYRUS_APP_HOST" => "syrus.example.test",
        "SYRUS_ALLOWED_HOSTS" => "syrus.example.test,syrus.internal.test",
        "SYRUS_ASSUME_SSL" => "true",
        "SYRUS_FORCE_SSL" => "true",
        "S3_BUCKET" => "syrus-attachments",
        "S3_ENDPOINT" => "http://minio.minio.svc.cluster.local:9000",
        "S3_REGION" => "us-east-1",
        "S3_ACCESS_KEY_ID" => "ak",
        "S3_SECRET_ACCESS_KEY" => "sk",
        "SYRUS_GIT_MIRROR_TOKEN" => "mirror-token"
      }
      saved = ENV.to_h.slice(*stash.keys)
      stash.each { |k, v| ENV[k] = v }
      ex.run
    ensure
      stash.keys.each { |k| ENV.delete(k) }
      saved.each { |k, v| ENV[k] = v }
    end

    it "invokes ClaudeInvocation with Claude-specific MCP config" do
      received = nil
      mcp_config = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        mcp_config = JSON.parse(File.read(kwargs[:mcp_config]))
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: nil)
      }

      result = adapter.run(prompt: "do it", log_sink: ->(*, **) { }, max_turns: 7)

      expect(result).to be_success
      expect(run.job_logs.order(:sequence).last.chunk).to include(
        "[mcp_config] server=syrus-mcp-sidecar",
        "alwaysLoad=true",
        "env_keys="
      )
      expect(received).to include(
        workspace_path: "/tmp/worktree",
        prompt: "do it",
        oauth_token: "oat-test",
        max_turns: 7,
        resume_session_id: "S-parent"
      )
      server = mcp_config.dig("mcpServers", "syrus-mcp-sidecar")
      expect(server["command"]).to end_with("/bin/syrus-mcp-sidecar")
      expect(server["args"]).to eq([ "--run-id", run.id.to_s ])
      expect(server["alwaysLoad"]).to be(true)
      expect(server["env"]).to include(
        "RAILS_ENV" => "production",
        "RAILS_MASTER_KEY" => "deadbeef",
        "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY" => "primary",
        "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY" => "deterministic",
        "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT" => "salt",
        "SECRET_KEY_BASE" => "secretsecret",
        "DATABASE_URL" => "sqlite3:///home/rails/.syrus/db/production.sqlite3",
        "SYRUS_DATABASE_PASSWORD" => "swordfish",
        # Docker Compose local mode runs production against SQLite files under
        # SYRUS_DATA_ROOT. Without these, the sidecar falls back to MySQL and
        # dies before replying to the MCP initialize request.
        "SYRUS_SQLITE" => "1",
        "SYRUS_DATA_ROOT" => "/home/rails/.syrus",
        "PATH" => "/opt/ruby/bin:/usr/local/bin:/usr/bin:/bin",
        "BUNDLE_WITHOUT" => "development:test",
        # Sidecar boots Rails production config; SYRUS_APP_HOST is
        # required at boot now that production has no baked-in host
        # default. Related host/SSL knobs should also cross the same
        # subprocess boundary so sidecar behavior matches the worker.
        "SYRUS_APP_HOST" => "syrus.example.test",
        "SYRUS_ALLOWED_HOSTS" => "syrus.example.test,syrus.internal.test",
        "SYRUS_ASSUME_SSL" => "true",
        "SYRUS_FORCE_SSL" => "true",
        # Sidecar boots Rails in production where eager_load triggers
        # Active Storage's S3Service.new at boot; the S3_* vars must
        # reach the subprocess or `Aws::S3::Resource#bucket(nil)`
        # raises and the sidecar dies before responding to claude's
        # MCP initialize handshake.
        "S3_BUCKET" => "syrus-attachments",
        "S3_ENDPOINT" => "http://minio.minio.svc.cluster.local:9000",
        "S3_REGION" => "us-east-1",
        "S3_ACCESS_KEY_ID" => "ak",
        "S3_SECRET_ACCESS_KEY" => "sk"
      )
      expect(server["env"]).not_to include(
        "SYRUS_GIT_MIRROR_TOKEN"
      )
    end

    it "threads disallowed_tools through to ClaudeInvocation" do
      received = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: nil)
      }

      adapter.run(prompt: "do it", log_sink: ->(*, **) { }, max_turns: 7,
                  disallowed_tools: %w[ReportFindings])

      expect(received[:disallowed_tools]).to eq(%w[ReportFindings])
    end

    it "forwards explicit model and effort_level through to ClaudeInvocation" do
      received = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: nil)
      }

      adapter.run(prompt: "do it", log_sink: ->(*, **) { }, max_turns: 7,
                  model: "claude-opus-4-7", effort_level: "high")

      expect(received[:model]).to eq("claude-opus-4-7")
      expect(received[:effort_level]).to eq("high")
    end

    it "passes nil model and effort_level by default, preserving current behavior" do
      received = nil
      RunJob.agent_runner = ->(**kwargs) {
        received = kwargs
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: nil)
      }

      adapter.run(prompt: "do it", log_sink: ->(*, **) { }, max_turns: 7)

      expect(received[:model]).to be_nil
      expect(received[:effort_level]).to be_nil
    end

    it "persists live_session_id on the Run when on_session_id callback fires" do
      RunJob.agent_runner = ->(**kwargs) {
        kwargs[:on_session_id].call("sid-live-abc")
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: "sid-live-abc")
      }

      adapter.run(prompt: "do it", log_sink: ->(*, **) { }, max_turns: 5)

      expect(run.reload.live_session_id).to eq("sid-live-abc")
    end

    it "refreshes the Claude usage probe after invocation, mirroring Codex's own probe wiring" do
      built = adapter # force Job/Run creation (which itself opportunistically probes) before stubbing
      RunJob.agent_runner = ->(**kwargs) {
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: nil)
      }
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      built.run(prompt: "do it", log_sink: ->(*, **) { })

      expect(ClaudeUsageProbe).to have_received(:refresh_for).with(user: user).once
    end

    it "still refreshes the Claude usage probe when the invocation itself raises" do
      built = adapter # force Job/Run creation (which itself opportunistically probes) before stubbing
      RunJob.agent_runner = ->(**kwargs) { raise "boom" }
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      expect { built.run(prompt: "do it", log_sink: ->(*, **) { }) }.to raise_error("boom")

      expect(ClaudeUsageProbe).to have_received(:refresh_for).with(user: user).once
    end

    it "does not probe when the user has no Claude OAuth token configured" do
      built = adapter # force Job/Run creation before clearing the token
      user.update!(claude_oauth_token: nil)
      RunJob.agent_runner = ->(**kwargs) {
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: nil, session_id: nil)
      }
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      built.run(prompt: "do it", log_sink: ->(*, **) { })

      expect(ClaudeUsageProbe).not_to have_received(:refresh_for)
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

    def success_result
      AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                  is_error: false, outcome: "success",
                                  final_text: nil, session_id: nil)
    end

    def run_and_capture_config
      mcp_config = nil
      RunJob.agent_runner = ->(**kwargs) {
        mcp_config = JSON.parse(File.read(kwargs[:mcp_config]))
        success_result
      }
      adapter.run(prompt: "do it", log_sink: ->(*, **) { }, max_turns: 7)
      mcp_config
    end

    def health_url
      "http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}#{PersistentMcpDaemon::HEALTH_PATH}"
    end

    after { Feature.clear_enabled_cache!("persistent_mcp_sidecar") }

    it "builds the existing stdio config and records no new diagnostics when the feature is disabled" do
      set_feature(false)

      mcp_config = run_and_capture_config

      expect(mcp_config.dig("mcpServers", "syrus-mcp-sidecar", "type")).to eq("stdio")
      expect(run.step.reload.details).not_to have_key("mcp_transport")
      expect(run.job_logs.pluck(:chunk).join("\n")).not_to include("[mcp_transport]")
    end

    it "falls back to stdio with an actionable reason and records diagnostics when the daemon is unreachable" do
      set_feature(true)
      stub_request(:get, health_url).to_raise(Errno::ECONNREFUSED)

      mcp_config = run_and_capture_config

      expect(mcp_config.dig("mcpServers", "syrus-mcp-sidecar", "type")).to eq("stdio")
      details = run.step.reload.details["mcp_transport"]
      expect(details["transport"]).to eq("stdio")
      expect(details["reason"]).to match(/\Adaemon_unreachable: /)
      expect(run.job_logs.pluck(:chunk).join("\n")).to include("[mcp_transport] transport=stdio reason=daemon_unreachable")
    end

    it "falls back to stdio when the daemon is healthy but not yet capable of dispatching workflow tools" do
      set_feature(true)
      stub_request(:get, health_url).to_return(
        status: 200,
        body: { status: "ok", identity: { worker_id: "w-1" }, capabilities: [] }.to_json
      )

      mcp_config = run_and_capture_config

      expect(mcp_config.dig("mcpServers", "syrus-mcp-sidecar", "type")).to eq("stdio")
      expect(run.step.reload.details.dig("mcp_transport", "reason")).to match(/\Adaemon_incompatible: /)
    end

    it "routes to the persistent daemon over HTTP with a signed invocation-context header when compatible" do
      set_feature(true)
      stub_request(:get, health_url).to_return(
        status: 200,
        body: { status: "ok", identity: { worker_id: "w-1" }, capabilities: [ "workflow_tools" ] }.to_json
      )

      mcp_config = run_and_capture_config

      server = mcp_config.dig("mcpServers", "syrus-mcp-sidecar")
      expect(server["type"]).to eq("http")
      expect(server["url"]).to eq("http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}/mcp/workflow/workflow_implement")

      token = server.dig("headers", PersistentMcpDaemon::INVOCATION_CONTEXT_HEADER)
      resolved = McpInvocationContext.resolve(token, worker_id: "w-1")
      expect(resolved.tool_context.run.id).to eq(run.id)

      details = run.step.reload.details["mcp_transport"]
      expect(details["transport"]).to eq("persistent")
      expect(details["reason"]).to be_nil
      expect(run.job_logs.pluck(:chunk).join("\n")).to include("[mcp_transport] transport=persistent daemon_worker_id=w-1")
    end

    it "routes non-implement workflow roles to their role-specific persistent daemon path" do
      review_step = Step.create!(workflow: run.step.workflow, kind: "adversarial_review", position: 99)
      review_run = review_step.runs.create!(job: job, trigger_kind: run.trigger_kind, agent_provider: "claude")
      review_adapter = described_class.new(run: review_run, workspace: workspace, parent_session_id: nil)
      set_feature(true)
      stub_request(:get, health_url).to_return(
        status: 200,
        body: { status: "ok", identity: { worker_id: "w-1" }, capabilities: [ "workflow_tools" ] }.to_json
      )
      mcp_config = nil
      RunJob.agent_runner = ->(**kwargs) {
        mcp_config = JSON.parse(File.read(kwargs[:mcp_config]))
        success_result
      }

      review_adapter.run(prompt: "review it", log_sink: ->(*, **) { }, max_turns: 7)

      expect(mcp_config.dig("mcpServers", "syrus-mcp-sidecar", "url"))
        .to eq("http://#{PersistentMcpDaemon.host}:#{PersistentMcpDaemon.port}/mcp/workflow/workflow_adversarial_reviewer")
    end
  end

  describe "#run_once" do
    it "uses a tmpdir without MCP or resume state" do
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
        oauth_token: "oat-test",
        timeout: 9,
        max_turns: 1,
        mcp_config: nil,
        resume_session_id: nil
      )
    end
  end

  describe ".invoke_one_shot" do
    it "refreshes the Claude usage probe after a one-shot invocation" do
      runner = ->(**kwargs) {
        AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                    is_error: false, outcome: "success",
                                    final_text: "ok", session_id: nil)
      }
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      Dir.mktmpdir do |dir|
        described_class.invoke_one_shot(
          workspace_path: dir, user: user, runner: runner, scope: "chat_title",
          prompt: "title this", log_sink: ->(*, **) { }, timeout: 5, max_turns: 1
        )
      end

      expect(ClaudeUsageProbe).to have_received(:refresh_for).with(user: user)
    end
  end

  describe "#record_result!" do
    it "persists cost and token usage from the invocation result" do
      result = AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: nil,
        cost_usd: 0.123456,
        input_tokens: 100,
        output_tokens: 20,
        cache_creation_input_tokens: 30,
        cache_read_input_tokens: 400
      )

      adapter.record_result!(result, log: ->(*) { })

      run.reload
      expect(run.cost_usd).to eq(BigDecimal("0.123456"))
      expect(run.input_tokens).to eq(100)
      expect(run.output_tokens).to eq(20)
      expect(run.cache_creation_input_tokens).to eq(30)
      expect(run.cache_read_input_tokens).to eq(400)
    end
  end

  describe "#session_capture" do
    it "reads Claude's canonical JSONL path when the invocation result did not include transcript data" do
      Dir.mktmpdir do |home|
        saved_home = ENV["HOME"]
        ENV["HOME"] = home
        path = ProviderSession.canonical_path_for(
          home: home,
          cwd: workspace.path,
          session_id: "S-captured"
        )
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "{\"type\":\"system\"}\n")
        result = AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                             is_error: false, outcome: "success",
                                             final_text: nil, session_id: "S-captured")

        capture = adapter.session_capture(result)

        expect(capture.provider).to eq("claude")
        expect(capture.session_id).to eq("S-captured")
        expect(capture.transcript_jsonl).to include("system")
        expect(capture.missing_message).to be_nil
      ensure
        ENV["HOME"] = saved_home
      end
    end

    it "does not read a transcript path for an unsafe session id" do
      result = AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false,
                                           is_error: false, outcome: "success",
                                           final_text: nil, session_id: "../outside")

      expect(Syrus::Host::ProviderSession).not_to receive(:canonical_path_for)

      capture = adapter.session_capture(result)

      expect(capture.provider).to eq("claude")
      expect(capture.session_id).to eq("../outside")
      expect(capture.transcript_jsonl).to be_nil
      expect(capture.missing_message).to include("invalid Claude session id")
    end
  end

  describe ".invoke_one_shot with a routed provider account" do
    it "uses the routed account credentials instead of the user's default" do
      routed = ProviderAccount.create!(
        user: user, provider_key: "claude", authentication_kind: "oauth_token",
        credential_payload: { "claude_oauth_token" => "routed-secret" }, position: 1
      )
      allow(ClaudeUsageProbe).to receive(:refresh_for)
      expect(ClaudeInvocation).to receive(:new)
        .with(anything, hash_including(oauth_token: "routed-secret")).and_return(double(:invocation, run: :ran))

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
