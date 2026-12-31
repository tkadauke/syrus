require "rails_helper"
require "tmpdir"

# Registers the real language plugins by constant in its top-level before,
# so it needs them installed rather than merely enabled.
RSpec.describe Steps::Prepare, requires_plugin: %w[ruby javascript python go] do
  # Build a Run wired to a workflow + step so the handler's
  # `workspace`, `log`, `repository`, `job` accessors all work.
  let_it_be(:job)      { Factories.job }
  let(:workflow) { job.workflows.last }
  let(:step)     { workflow.steps.first.tap { |s| s.update!(kind: "prepare") } }
  let(:run)      { step.runs.first || step.runs.create!(job: job, trigger_kind: workflow.trigger_kind) }
  let(:handler)  { described_class.new(run) }

  around do |ex|
    Dir.mktmpdir("syrus-prepare") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    # Stub the workspace so we don't actually clone anything; the
    # handler's `workspace.path` returns our tmpdir.
    fake_ws = prepared_step_workspace(workflow, path: @ws_path)
    allow(handler).to receive(:workspace).and_return(fake_ws)
    allow(WorkerCapabilities).to receive(:environment_fingerprint_metadata).and_return({})

    # RepoPrepPlan's Gemfile auto-detect signal now comes entirely from the
    # `ruby` plugin's Ecosystem provider (no more RepoPrepPlan::AUTO_DETECT
    # fallback). Register the real bundled plugin, mirroring its engine.rb
    # manifest, so Gemfile-based specs below exercise production wiring.
    unless Syrus::PluginRegistry.registered_names.include?("ruby")
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "ruby", version: Syrus::PluginApi.default_version, prepare_priority: 10,
        family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
          family: :ecosystem, provider: "Ruby::Ecosystem", implements: %i[detect_prepare]
        ) ]
      )
    end
  end

  after { Syrus::PluginRegistry.reset! }

  def stub_prepare_process_runner(fake_runner, &observer)
    allow(ProcessRunner).to receive(:new).and_call_original
    allow(ProcessRunner).to receive(:new).with(hash_including(kind: "prepare")) do |**kwargs|
      observer&.call(kwargs)
      fake_runner
    end
  end

  it "no-ops cleanly when there are no commands to run" do
    # Empty workspace → auto-detect finds nothing → empty plan
    expect { handler.call }.not_to raise_error

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("no commands to run")
    expect(workflow.reload.artifact("prepare_failure")).to be_nil
    expect(step.reload.details["prepare_failure"]).to be_nil
    expect(workflow.artifact("prepared_workspace")).to include(
      "source" => "auto-detect",
      "commands" => [],
      "prepare_fingerprint" => PreparedWorkspaceArchive.prepare_fingerprint_for(RepoPrepPlan.for(@ws_path))
    )
    expect(PreparedWorkspaceState.new(@ws_path).commands).to eq([])
    expect(WorkspaceReuseOutcome.last).to have_attributes(
      run_id: run.id,
      kind: "prepare",
      outcome: "skipped"
    )
  end

  it "fails loudly when explicit prepare config has the wrong type" do
    File.write(@ws_path.join(".syrus.yml"), "prepare: bundle install\n")

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
      expect(error.problem.code).to eq("validation_or_user_error")
      expect(error.evidence).to include(configuration_error: true)
    end

    failure = workflow.reload.artifact("prepare_failure")
    expect(failure).to include(
      "command" => ".syrus.yml",
      "workdir" => @ws_path.to_s,
      "configuration_error" => true,
      "message" => include("must be an array")
    )
    expect(step.reload.details["prepare_failure"]).to eq(failure)
    expect(workflow.artifact("prepared_workspace")).to be_nil

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("invalid prepare configuration")
    expect(chunks).not_to include("no commands to run; skipping")
  end

  it "fails loudly when .syrus.yml cannot be parsed" do
    File.write(@ws_path.join(".syrus.yml"), "prepare:\n  - bundle install\n  -\nbroken: [\n")

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
      expect(error.problem.code).to eq("validation_or_user_error")
      expect(error.evidence).to include(configuration_error: true)
    end

    failure = workflow.reload.artifact("prepare_failure")
    expect(failure).to include(
      "configuration_error" => true,
      "message" => include("YAML parse error")
    )
    expect(workflow.artifact("prepared_workspace")).to be_nil
  end

  it "clears a stale prepare_failure/mise_install_failure left by an earlier attempt once this attempt runs" do
    # A retry reopens and reuses the same Step *and* Workflow (RetryFailedStepEnqueuer),
    # only adding a new Run -- so a failure recorded on step.details AND
    # workflow.artifacts by an earlier, failed attempt would otherwise still
    # be there after a later attempt succeeds: the UI would keep rendering it
    # on top of the step panel, and Steps::GraderFanout/PreflightGraderFanout
    # would keep treating the stale workflow artifact as a permanent veto
    # against publishing the prepared-workspace archive for distributed
    # grader reuse.
    step.update!(details: {
      "prepare_failure" => { "command" => "bundle install", "exit_status" => 5 },
      "mise_install_failure" => { "command" => "mise install", "exit_status" => 1, "soft" => true }
    })
    workflow.update!(artifacts: {
      "prepare_failure" => { "command" => "bundle install", "exit_status" => 5 },
      "mise_install_failure" => { "command" => "mise install", "exit_status" => 1, "soft" => true }
    })

    expect { handler.call }.not_to raise_error

    expect(step.reload.details["prepare_failure"]).to be_nil
    expect(step.reload.details["mise_install_failure"]).to be_nil
    expect(workflow.reload.artifact("prepare_failure")).to be_nil
    expect(workflow.reload.artifact("mise_install_failure")).to be_nil
  end

  it "clears failures from the locked row without reverting concurrently written artifacts" do
    stale_workflow = workflow
    current_workflow = Workflow.find(workflow.id)
    current_workflow.update!(artifacts: {
      "prepare_failure" => { "command" => "bundle install" },
      "concurrent_result" => "keep"
    })

    expect { handler.call }.not_to raise_error

    expect(stale_workflow.reload.artifact("prepare_failure")).to be_nil
    expect(stale_workflow.artifact("concurrent_result")).to eq("keep")
  end

  it "runs each command from .syrus.yml in order" do
    File.write(@ws_path.join(".syrus.yml"), <<~YAML)
      prepare:
        - echo first
        - echo second
    YAML

    handler.call

    chunks = run.reload.job_logs.pluck(:chunk)
    # Ordered: announcement of cmd1, output, announcement of cmd2, output
    cmd_announces = chunks.select { |c| c.include?("$ echo") }
    expect(cmd_announces.size).to eq(2)
    expect(cmd_announces.first).to include("(1/2) $ echo first")
    expect(cmd_announces.last).to include("(2/2) $ echo second")
    expect(chunks.join("\n")).to include("first")
    expect(chunks.join("\n")).to include("second")
    expect(chunks.last).to include("all commands completed successfully")
    expect(workflow.reload.artifact("prepare_failure")).to be_nil
    expect(step.reload.details["prepare_failure"]).to be_nil
    expect(workflow.artifact("prepared_workspace")).to include(
      "source" => ".syrus.yml",
      "commands" => [ "echo first", "echo second" ],
      "prepare_fingerprint" => PreparedWorkspaceArchive.prepare_fingerprint_for(RepoPrepPlan.for(@ws_path))
    )
    expect(PreparedWorkspaceState.new(@ws_path).commands).to eq([ "echo first", "echo second" ])
    expect(WorkspaceReuseOutcome.last).to have_attributes(
      run_id: run.id,
      kind: "prepare",
      outcome: "rebuilt"
    )
  end

  it "auto-detects bundle install on a Gemfile-bearing repo" do
    File.write(@ws_path.join("Gemfile"), "")
    # Stub bash so we don't actually run bundle in the test sandbox
    allow(handler).to receive(:run_shell) do |cmd, **|
      run.job_logs.create!(sequence: (run.job_logs.maximum(:sequence) || -1) + 1,
                           chunk: "[stub-ran] #{cmd}")
      true
    end

    handler.call

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("source: auto-detect (Ruby)")
    expect(chunks).to include("[stub-ran] bundle install")
  end

  describe "worker environment checks" do
    before do
      File.write(@ws_path.join(".syrus.yml"), "prepare:\n  - bundle install\n")
      File.write(@ws_path.join("Gemfile.lock"), "GEM\n  specs:\n    mysql2 (0.5.7)\n")
    end

    def local_smoke(failed)
      allow(WorkerCapabilities).to receive(:current).and_return(
        capabilities: { "os" => [ "linux" ] },
        diagnostics: { "environment_smoke" => {
          "failed" => failed,
          "checks" => failed.to_h { |name| [ name, { "status" => "failed", "reason" => "no mysql_config found" } ] }
        } }
      )
    end

    it "records what the repository's prepare plan needs from a worker" do
      local_smoke([])
      allow(handler).to receive(:run_shell).and_return(true)

      handler.call

      expect(job.repository.reload.worker_environment_requirements).to include("bundler", "c_compiler", "mysql_client", "ruby")
    end

    # Regression: `bundle install` failed to build mysql2 on a worker whose
    # MySQL client libraries had gone, which read like a broken lockfile.
    it "stops before running the plan, naming the failed check, when this worker cannot run it" do
      local_smoke([ "mysql_client" ])
      expect(handler).not_to receive(:run_shell)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        # The worker's defect, routed like any other missing dependency.
        expect(error.problem.code).to eq("worker_environment_missing")
        expect(error.problem.evidence).to include(failed_checks: [ "mysql_client" ])
      }
      expect(workflow.reload.artifact("prepare_failure")).to include(
        "environment_check_failures" => { "mysql_client" => "no mysql_config found" }
      )
      expect(job.repository.reload.worker_environment_requirements).to include("mysql_client")
    end

    it "only warns for a guessed plan" do
      File.delete(@ws_path.join(".syrus.yml"))
      File.write(@ws_path.join("Gemfile"), "")
      local_smoke([ "mysql_client" ])
      allow(handler).to receive(:run_shell).and_return(true)

      expect { handler.call }.not_to raise_error
      expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include("warning: this worker failed environment checks the guessed plan needs")
    end
  end

  # `bundle install --jobs 4` can start building a native extension before the
  # gem that extension needs *at build time* has finished installing. The same
  # command then succeeds, because the first attempt left the missing gem
  # behind. A production Job lost a landing and its approval to that race.
  describe "retrying a failed command" do
    def result(exit_status:, timed_out: false)
      ProcessRunner::Result.new(
        exit_status: exit_status, timed_out: timed_out, stopped: false,
        silent_timed_out: false, operator_killed: false, aliveness_failed: false,
        duration_s: 0.1, spawned_process_id: nil
      )
    end

    before do
      File.write(@ws_path.join(".syrus.yml"), <<~YAML)
        prepare:
          - bundle install --jobs 4
      YAML
    end

    it "succeeds when a failed command passes on the second attempt" do
      fake_runner = instance_double(ProcessRunner)
      allow(fake_runner).to receive(:run).and_return(result(exit_status: 5), result(exit_status: 0))
      stub_prepare_process_runner(fake_runner)

      expect { handler.call }.not_to raise_error

      expect(workflow.reload.artifact("prepared_workspace")).to include("commands" => [ "bundle install --jobs 4" ])
      expect(workflow.reload.artifact("prepare_failure")).to be_nil
    end

    it "still fails when both attempts fail" do
      fake_runner = instance_double(ProcessRunner)
      allow(fake_runner).to receive(:run).and_return(result(exit_status: 5), result(exit_status: 7))
      stub_prepare_process_runner(fake_runner)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)
      expect(workflow.reload.artifact("prepare_failure")).to include("exit_status" => 7)
      expect(workflow.artifact("prepared_workspace")).to be_nil
    end

    # A timeout means the command is genuinely too slow. Retrying would spend
    # another full PER_COMMAND_TIMEOUT to learn the same thing, and landing
    # speed matters.
    it "does not retry a command that timed out" do
      fake_runner = instance_double(ProcessRunner)
      allow(fake_runner).to receive(:run).and_return(result(exit_status: nil, timed_out: true))
      stub_prepare_process_runner(fake_runner)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)

      expect(fake_runner).to have_received(:run).once
    end
  end

  # The step that ran the command declares why it failed, from the command's
  # own exit status and output, so the run classifier never has to guess it
  # back out of the logs.
  describe "declaring why a command failed" do
    def result(exit_status:, timed_out: false)
      ProcessRunner::Result.new(
        exit_status: exit_status, timed_out: timed_out, stopped: false,
        silent_timed_out: false, operator_killed: false, aliveness_failed: false,
        duration_s: 0.1, spawned_process_id: nil
      )
    end

    def stub_command_output(output, exit_status:, timed_out: false)
      fake_runner = instance_double(ProcessRunner)
      sink = nil
      allow(fake_runner).to receive(:run) do
        sink&.call(output)
        result(exit_status: exit_status, timed_out: timed_out)
      end
      stub_prepare_process_runner(fake_runner) { |kwargs| sink = kwargs.fetch(:on_output_chunk) }
    end

    def failure_problem
      handler.call
      raise "expected prepare to fail"
    rescue Steps::Base::StepFailed => e
      e.problem
    end

    before do
      File.write(@ws_path.join(".syrus.yml"), <<~YAML)
        prepare:
          - bundle install --jobs 4
      YAML
    end

    it "declares a native extension that cannot link the worker's missing dependency, naming the gem and library" do
      stub_command_output(<<~OUT, exit_status: 5)
        Fetching timeout 0.6.1
        Installing mysql2 0.5.7 with native extensions
        ld: library 'zstd' not found
        clang: error: linker command failed with exit code 1 (use -v to see invocation)
        /opt/syrus/rubies/3.4.10/lib/ruby/3.4.0/bundler/settings.rb:159:in
        'Bundler::Settings#temporary'
        An error occurred while installing mysql2 (0.5.7), and Bundler cannot continue.
      OUT

      problem = failure_problem

      expect(problem.code).to eq("worker_environment_missing")
      expect(problem.evidence).to include(command: "bundle install --jobs 4", failed_package: "mysql2 (0.5.7)", missing_name: "zstd")
    end

    it "declares a lockfile that does not resolve the repository's own non-retryable failure" do
      stub_command_output("npm error code ERESOLVE\nnpm error ERESOLVE unable to resolve dependency tree\n", exit_status: 1)

      problem = failure_problem
      expect(problem.code).to eq("prepare_install_failed")
      expect(problem).not_to be_retryable
    end

    it "declares a failed command retryable when the registry probe finds no registry reachable" do
      stub_command_output("npm error network aborted\n", exit_status: 1)
      allow(PrepareNetworkProbe).to receive(:reachable?).and_return(false)

      expect(failure_problem.code).to eq("prepare_network_transient")
    end

    it "does not read a connection reset in the output as a network failure while the registries are reachable" do
      stub_command_output("npm error code ECONNRESET\nnpm error network aborted\n", exit_status: 1)

      expect(failure_problem.code).to eq("prepare_install_failed")
    end

    it "declares a timed-out command a retryable timeout" do
      stub_command_output("Installing nokogiri 1.19.7\n", exit_status: nil, timed_out: true)

      expect(failure_problem.code).to eq("timeout")
    end

    it "declares an invalid prepare configuration a non-retryable user error" do
      File.write(@ws_path.join(".syrus.yml"), "prepare: 42\n")

      expect(failure_problem.code).to eq("validation_or_user_error")
    end

    it "records the declared code on the run's diagnostic" do
      stub_command_output("ld: library 'zstd' not found\n", exit_status: 5)

      begin
        handler.call
      rescue Steps::Base::StepFailed => e
        CaptureRunDiagnostic.capture(run, e)
      end

      expect(run.reload.run_diagnostic.problem_code).to eq("worker_environment_missing")
    end
  end

  it "runs commands with workspace-local dependency paths" do
    File.write(@ws_path.join(".syrus.yml"), <<~YAML)
      prepare:
        - bundle install
    YAML
    old_bundle_without = ENV["BUNDLE_WITHOUT"]
    ENV["BUNDLE_WITHOUT"] = "development:test"
    captured_env = nil
    fake_runner = instance_double(ProcessRunner)
    allow(fake_runner).to receive(:run).and_return(
      ProcessRunner::Result.new(
        exit_status: 0,
        timed_out: false,
        stopped: false,
        silent_timed_out: false,
        operator_killed: false,
        aliveness_failed: false,
        duration_s: 0.1,
        spawned_process_id: nil
      )
    )
    stub_prepare_process_runner(fake_runner) { |kwargs| captured_env = kwargs.fetch(:env) }

    handler.call

    deps = @ws_path.join(".syrus", "deps")
    expect(captured_env).to include(
      "BUNDLE_PATH" => deps.join("bundle").to_s,
      "BUNDLE_APP_CONFIG" => deps.join("bundle-config").to_s,
      "BUNDLE_USER_HOME" => deps.join("bundle-home").to_s,
      "BUNDLE_USER_CACHE" => deps.join("bundle-cache").to_s,
      "NPM_CONFIG_CACHE" => deps.join("npm-cache").to_s,
      "YARN_CACHE_FOLDER" => deps.join("yarn-cache").to_s,
      "COREPACK_HOME" => deps.join("corepack").to_s
    )
    expect(captured_env).not_to have_key("BUNDLE_WITHOUT")
  ensure
    ENV["BUNDLE_WITHOUT"] = old_bundle_without
  end

  it "raises StepFailed when a prepare command exits non-zero" do
    File.write(@ws_path.join(".syrus.yml"), <<~YAML)
      prepare:
        - bash -c 'printf "alpha\\\\nbeta\\\\n"; exit 7'
    YAML
    expect { handler.call }.to raise_error(Steps::Base::StepFailed)

    failure = workflow.reload.artifact("prepare_failure")
    expect(failure).to include(
      "command" => "bash -c 'printf \"alpha\\\\nbeta\\\\n\"; exit 7'",
      "workdir" => @ws_path.to_s,
      "exit_status" => 7,
      "timed_out" => false,
      "output_tail" => include("alpha", "beta")
    )
    expect(step.reload.details["prepare_failure"]).to eq(failure)

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("[prepare] failure: prepare command failed (exit 7)")
    expect(chunks).to include("alpha")
    expect(chunks).to include("beta")
    # Explicit commands are hard failures, never tagged soft.
    expect(workflow.reload.artifact("prepare_failure")).not_to include("soft")
  end

  it "soft-fails a guessed (auto-detected) command instead of aborting the chain" do
    # No .syrus.yml: the Gemfile drives auto-detect → `bundle install`,
    # which Syrus only guessed. A non-zero exit must NOT raise, so the
    # agent still gets to run (and can add a .syrus.yml or fix the repo).
    File.write(@ws_path.join("Gemfile"), "")
    fake_runner = instance_double(ProcessRunner)
    allow(fake_runner).to receive(:run).and_return(
      ProcessRunner::Result.new(
        exit_status: 7,
        timed_out: false,
        stopped: false,
        silent_timed_out: false,
        operator_killed: false,
        aliveness_failed: false,
        duration_s: 0.1,
        spawned_process_id: nil
      )
    )
    stub_prepare_process_runner(fake_runner)

    expect { handler.call }.not_to raise_error

    failure = workflow.reload.artifact("prepare_failure")
    expect(failure).to include(
      "command" => "bundle install",
      "exit_status" => 7,
      "soft" => true
    )
    expect(step.reload.details["prepare_failure"]).to eq(failure)

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("source: auto-detect (Ruby)")
    expect(chunks).to include("WARNING (guessed command, non-fatal)")
    expect(chunks).to include("handing off to the agent without it")
    # The success line must NOT print — setup did not complete.
    expect(chunks).not_to include("all commands completed successfully")
  end

  describe ".prep_extra_env" do
    # A :step_environment provider only needs #forwarded_env_keys; #extra_env
    # is the optional companion for values a plugin computes per scope
    # (PrepareScope) rather than merely forwards from the worker pod's own
    # ENV. `scope` generalizes beyond Workflow so ChatWorkspacePrepareJob's
    # chat-session-scoped prepare can supply the same hook — see
    # PrepareScope and Syrus::Plugin::StepEnvironment.
    let(:computing_provider) do
      Class.new do
        include Syrus::Plugin::StepEnvironment
        def self.forwarded_env_keys = []
        def self.extra_env(scope:, workspace_path:) = { "FAKE_COMPUTED" => "#{scope.cache_key}-#{workspace_path}" }
      end
    end

    let(:silent_provider) do
      Class.new do
        include Syrus::Plugin::StepEnvironment
        def self.forwarded_env_keys = []
      end
    end

    let(:raising_provider) do
      Class.new do
        include Syrus::Plugin::StepEnvironment
        def self.forwarded_env_keys = []
        def self.extra_env(scope:, workspace_path:) = raise("boom")
      end
    end

    let(:scope) { PrepareScope.for_workflow(workflow) }

    after { Syrus::PluginRegistry.reset! }

    it "merges computed values from a provider that implements #extra_env" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "fake_extra_env", version: "1.0.0", provides: { step_environment: computing_provider })

      extra = described_class.prep_extra_env(scope: scope, workspace_path: @ws_path)

      expect(extra["FAKE_COMPUTED"]).to eq("workflow:#{workflow.id}-#{@ws_path}")
    end

    it "is a no-op for a provider that only implements #forwarded_env_keys" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "fake_silent", version: "1.0.0", provides: { step_environment: silent_provider })

      expect(described_class.prep_extra_env(scope: scope, workspace_path: @ws_path)).not_to have_key("FAKE_COMPUTED")
    end

    it "logs and continues when a provider's #extra_env raises" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "fake_raising", version: "1.0.0", provides: { step_environment: raising_provider })

      expect { described_class.prep_extra_env(scope: scope, workspace_path: @ws_path) }.not_to raise_error
    end

    it "computes distinct values for a chat-session scope on the same repository" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "fake_extra_env", version: "1.0.0", provides: { step_environment: computing_provider })
      chat_session = ChatSession.create!(user: job.user)
      chat_scope = PrepareScope.for_chat_session(chat_session, repository: job.repository)

      extra = described_class.prep_extra_env(scope: chat_scope, workspace_path: @ws_path)

      expect(extra["FAKE_COMPUTED"]).to eq("chat:#{chat_session.id}-#{@ws_path}")
    end
  end

  describe "plugin detection" do
    it "records the detected plugin set as a workflow artifact readable by a later step" do
      File.write(@ws_path.join("Gemfile"), "")
      allow(handler).to receive(:run_shell).and_return(true)

      handler.call

      expect(workflow.reload.artifact("detected_plugins")).to eq([ "ruby" ])
      # Any later Step in the same Run reads through the same Workflow
      # record and reader helper — no re-derivation needed.
      later_step_workflow = Workflow.find(workflow.id)
      expect(later_step_workflow.detected_plugins).to eq([ "ruby" ])

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("[prepare] detected: ruby")
    end

    it "records an empty set and a 'none' log line when nothing matches" do
      handler.call

      expect(workflow.reload.artifact("detected_plugins")).to eq([])
      expect(workflow.reload.detected_plugins).to eq([])

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("[prepare] detected: none")
    end

    it "stamps the widened observation on the repository so disabled plugins can be recommended" do
      File.write(@ws_path.join("Gemfile"), "")
      allow(handler).to receive(:run_shell).and_return(true)
      allow(RepoPluginDetector).to receive(:observed_for).and_return(%w[ruby some_disabled_plugin])

      handler.call

      repository = run.job.repository.reload
      expect(repository.plugin_signals).to eq(%w[ruby some_disabled_plugin])
      expect(repository.plugin_signals_observed_at).to be_within(1.minute).of(Time.current)
    end

    it "does not fail prepare when the observation cannot be stamped" do
      allow(RepoPluginDetector).to receive(:observed_for).and_raise("boom")

      expect { handler.call }.not_to raise_error

      expect(workflow.reload.artifact("detected_plugins")).to eq([])
      expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include("plugin signal observation skipped")
    end
  end

  describe "target graph diagnostics" do
    it "logs a single low-noise summary line and artifact for an ordinary root-only repo" do
      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("[prepare] target graph: source=none targets=1 (//:repo)")

      diagnostics = workflow.reload.artifact("target_graph_diagnostics")
      expect(diagnostics).to include(
        "source" => "none",
        "target_labels" => [ "//:repo" ],
        "target_count" => 1,
        "error" => nil
      )
    end

    it "shows compiled target labels for root legacy grade config" do
      File.write(@ws_path.join(".syrus.yml"), <<~YAML)
        grade:
          - name: tests
            run: bin/rspec
      YAML

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("[prepare] target graph: source=.syrus.yml targets=2 (//:grade/tests, //:repo)")

      diagnostics = workflow.reload.artifact("target_graph_diagnostics")
      expect(diagnostics["target_labels"]).to contain_exactly("//:repo", "//:grade/tests")
      expect(diagnostics["error"]).to be_nil
    end

    it "logs target diagnostics before failing loudly on invalid .syrus.yml sections" do
      File.write(@ws_path.join(".syrus.yml"), <<~YAML)
        formatters:
          not_an_array: true
      YAML

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code).to eq("validation_or_user_error")
        expect(error.evidence).to include(configuration_error: true)
      end

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("[prepare] target graph compilation failed: .syrus.yml:")

      diagnostics = workflow.reload.artifact("target_graph_diagnostics")
      expect(diagnostics["error"]).to include(".syrus.yml:")
      expect(diagnostics["target_labels"]).to eq([ "//:repo" ])
      expect(workflow.reload.artifact("prepare_failure")).to include(
        "configuration_error" => true,
        "message" => include("formatters: must be an array")
      )
    end
  end

  describe "mise install" do
    let(:success_result) do
      ProcessRunner::Result.new(
        exit_status: 0, timed_out: false, stopped: false,
        silent_timed_out: false, operator_killed: false,
        aliveness_failed: false, duration_s: 0.5, spawned_process_id: nil
      )
    end

    let(:failure_result) do
      ProcessRunner::Result.new(
        exit_status: 1, timed_out: false, stopped: false,
        silent_timed_out: false, operator_killed: false,
        aliveness_failed: false, duration_s: 0.5, spawned_process_id: nil
      )
    end

    it "skips mise install when no version files are present" do
      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).not_to include("mise install")
      expect(workflow.reload.artifact("mise_install_failure")).to be_nil
    end

    def expect_mise_install_ran
      fake_runner = instance_double(ProcessRunner, run: success_result)
      stub_prepare_process_runner(fake_runner)

      handler.call

      expect(ProcessRunner).to have_received(:new).with(
        hash_including(command: [ "mise", "install" ], timeout: Steps::Prepare::MISE_INSTALL_TIMEOUT)
      )
      expect(workflow.reload.artifact("mise_install_failure")).to be_nil
    end

    Steps::Prepare::UNIVERSAL_MISE_VERSION_FILES.each do |version_file|
      it "detects the universal #{version_file} and runs mise install" do
        File.write(@ws_path.join(version_file), "ruby 3.4.0\n")
        expect_mise_install_ran
      end
    end

    it "detects a universal version file with zero Ecosystem prepare providers registered" do
      Syrus::PluginRegistry.reset!
      # reset! wipes every registered plugin, including the agent_provider
      # plugins the global support hook pre-registers — but this test only
      # cares about zero Ecosystem prepare providers. Re-register just the
      # agent_provider Steps::Prepare's plugin detection now writes a
      # workflow artifact on every run, which re-validates the whole record
      # (including the pre-existing "claude" agent_provider against
      # User.agent_providers).
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "claude_agent", version: "0", category: "agent_provider",
        provides: { agent_provider: AgentProviders::Claude }
      )
      File.write(@ws_path.join(".tool-versions"), "ruby 3.4.0\n")
      expect_mise_install_ran
    end

    context "with every bundled language plugin registered", requires_plugin: %w[ruby javascript python go] do
      before do
        unless Syrus::PluginRegistry.registered_names.include?("javascript")
          Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
            name: "javascript", version: Syrus::PluginApi.default_version, prepare_priority: 20,
            family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
              family: :ecosystem, provider: "JavaScript::Ecosystem", implements: %i[detect_prepare]
            ) ]
          )
        end

        unless Syrus::PluginRegistry.registered_names.include?("python")
          Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
            name: "python", version: Syrus::PluginApi.default_version, prepare_priority: 30,
            family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
              family: :ecosystem, provider: "Python::Ecosystem", implements: %i[detect_prepare]
            ) ]
          )
        end

        unless Syrus::PluginRegistry.registered_names.include?("go")
          Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
            name: "go", version: Syrus::PluginApi.default_version, prepare_priority: 40,
            family_provides: [ Syrus::Plugin::FamilyDeclaration.build(
              family: :ecosystem, provider: "Go::Ecosystem", implements: %i[detect_prepare]
            ) ]
          )
        end
      end

      {
        ".ruby-version"   => "ruby",
        ".node-version"   => "javascript",
        ".python-version" => "python",
        ".go-version"     => "go"
      }.each do |version_file, plugin_name|
        it "detects #{version_file} declared by the #{plugin_name} plugin and runs mise install" do
          File.write(@ws_path.join(version_file), "3.4.0\n")
          expect_mise_install_ran
        end

        it "does not run mise install for #{version_file} when the #{plugin_name} plugin is disabled" do
          File.write(@ws_path.join(version_file), "3.4.0\n")
          PluginRecord.find_by!(name: plugin_name).update!(enabled: false)

          handler.call

          chunks = run.reload.job_logs.pluck(:chunk).join("\n")
          expect(chunks).not_to include("mise install")
        end
      end
    end

    context "when a version file is present" do
      before { File.write(@ws_path.join(".tool-versions"), "ruby 3.4.0\n") }

      it "runs mise install in the workspace directory with the scrubbed env" do
        captured_kwargs = nil
        fake_runner = instance_double(ProcessRunner, run: success_result)
        stub_prepare_process_runner(fake_runner) do |kwargs|
          captured_kwargs = kwargs if kwargs[:command] == [ "mise", "install" ]
        end

        handler.call

        expect(captured_kwargs).to include(
          command: [ "mise", "install" ],
          timeout: Steps::Prepare::MISE_INSTALL_TIMEOUT
        )
        expect(Pathname.new(captured_kwargs.fetch(:mounts).workdir)).to eq(@ws_path)
        expect(captured_kwargs[:env]).not_to have_key("BUNDLE_WITHOUT")
        expect(captured_kwargs[:env]).not_to have_key("RAILS_ENV")
      end

      it "soft-fails when mise install exits non-zero, records artifact, and continues" do
        fake_runner = instance_double(ProcessRunner, run: failure_result)
        stub_prepare_process_runner(fake_runner)

        expect { handler.call }.not_to raise_error

        failure = workflow.reload.artifact("mise_install_failure")
        expect(failure).to include(
          "command" => "mise install",
          "exit_status" => 1,
          "soft" => true
        )
        expect(step.reload.details["mise_install_failure"]).to eq(failure)

        chunks = run.reload.job_logs.pluck(:chunk).join("\n")
        expect(chunks).to include("[prepare] WARNING (mise install, non-fatal)")
      end

      it "soft-fails when mise install times out, records artifact, and continues" do
        timed_out_result = ProcessRunner::Result.new(
          exit_status: nil, timed_out: true, stopped: false,
          silent_timed_out: false, operator_killed: false,
          aliveness_failed: false, duration_s: Steps::Prepare::MISE_INSTALL_TIMEOUT.to_f,
          spawned_process_id: nil
        )
        fake_runner = instance_double(ProcessRunner, run: timed_out_result)
        stub_prepare_process_runner(fake_runner)

        expect { handler.call }.not_to raise_error

        failure = workflow.reload.artifact("mise_install_failure")
        expect(failure).to include("soft" => true, "timed_out" => true)

        chunks = run.reload.job_logs.pluck(:chunk).join("\n")
        expect(chunks).to include("[prepare] WARNING (mise install, non-fatal)")
        expect(chunks).to include("timed out after")
      end
    end
  end

  describe "#stream_buffered" do
    it "coalesces a 640 KB burst instead of flushing each byte-threshold chunk" do
      data = 40.times.map { |i| i.to_s.rjust(4, "0") + ("x" * (16 * 1024 - 4)) }.join

      stream(data)

      logs = run.job_logs.order(:sequence).pluck(:chunk)
      expect(logs.count).to be <= 2
      expect(logs.join).to eq(data)
    end

    it "forces flushes at LOG_FLUSH_MAX_BUF during sustained high-rate output" do
      data = 3.times.map { |i| i.to_s.rjust(4, "0") + ("x" * (Steps::Base::LOG_FLUSH_MAX_BUF - 4)) }.join

      freeze_time do
        stream(data)
      end

      logs = run.job_logs.order(:sequence).pluck(:chunk)
      expect(logs.count).to eq(3)
      expect(logs.all? { |chunk| chunk.bytesize >= Steps::Base::LOG_FLUSH_MAX_BUF }).to be(true)
      expect(logs.join).to eq(data)
    end

    def stream(data)
      reader, writer = IO.pipe
      writer_thread = Thread.new do
        writer.write(data)
        writer.close
      end

      handler.send(:stream_buffered, reader)
      writer_thread.join
    ensure
      reader&.close unless reader&.closed?
      writer&.close unless writer&.closed?
    end
  end
end
