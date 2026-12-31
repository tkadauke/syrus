require "rails_helper"
require "tmpdir"

RSpec.describe Steps::Format do
  let_it_be(:job)      { Factories.job }
  let(:workflow) { job.workflows.last }
  let(:step)     { workflow.steps.first.tap { |s| s.update!(kind: "format") } }
  let(:run)      { step.runs.first || step.runs.create!(job: job, trigger_kind: workflow.trigger_kind) }
  let(:handler)  { described_class.new(run) }

  let(:success_result) do
    ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false,
      silent_timed_out: false, operator_killed: false,
      aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
  end

  around do |ex|
    Dir.mktmpdir("syrus-format") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path, base_ref: "main")
    allow(handler).to receive(:workspace).and_return(fake_ws)
    allow(handler).to receive(:commit_agent_changes)
    allow(handler).to receive(:changed_files).and_return(%w[app/models/thing.rb])
    allow(handler).to receive(:revert_out_of_scope_changes)
  end

  after { Syrus::PluginRegistry.reset! }

  def write_syrus_yml(contents)
    @ws_path.join(".syrus.yml").write(contents)
  end

  def record_target_health(label)
    graph = TargetGraph::Compiler.compile(@ws_path)
    target = graph.target(TargetGraph::Label.parse(label))
    fingerprints = TargetGraph::Fingerprints.for_target(
      workspace_path: @ws_path,
      graph: graph,
      label: target.label
    )
    TargetHealthRecorder.record!(
      repository: job.repository,
      target_label: target.label.to_s,
      project_id: target.project_id,
      commit_sha: "previous123",
      input_fingerprint: fingerprints.input_fingerprint,
      command_fingerprint: fingerprints.command_fingerprint,
      environment_fingerprint: fingerprints.environment_fingerprint,
      status: "passed"
    )
  end

  def register_autofix_provider(command)
    provider = Class.new
    provider.define_singleton_method(:autofix) do |context|
      @last_context = context
      command
    end
    provider.define_singleton_method(:last_context) { @last_context }
    register_ecosystem_provider(name: "autofix-#{provider.object_id}", provider:, implements: %i[autofix])
    provider
  end

  def initialize_git_workspace(files)
    git("init", "-q", "-b", "main", @ws_path.to_s)
    git("-C", @ws_path.to_s, "config", "user.email", "test@example.com")
    git("-C", @ws_path.to_s, "config", "user.name", "Test")
    files.each do |path, contents|
      @ws_path.join(path).tap { |file| file.dirname.mkpath }.write(contents)
    end
    git("-C", @ws_path.to_s, "add", ".")
    git("-C", @ws_path.to_s, "commit", "-q", "-m", "initial")
    git("-C", @ws_path.to_s, "switch", "-q", "-c", "work")
    allow(handler).to receive(:revert_out_of_scope_changes).and_call_original
  end

  def expect_formatted_commit(path, content)
    git = GitRunner.new
    expect(git.run("show", "HEAD:#{path}", chdir: @ws_path.to_s)).to eq(content)
    expect(git.run("log", "-1", "--format=%s", chdir: @ws_path.to_s).strip).to eq("Format: apply deterministic formatting")
  end

  def git(*args)
    return if system("git", *args, out: File::NULL, err: File::NULL)

    raise "git #{args.join(' ')} failed"
  end

  describe "no changed files" do
    it "skips without consulting .syrus.yml or plugin providers" do
      allow(handler).to receive(:changed_files).and_return([])
      register_autofix_provider("echo fixed")
      expect(handler).not_to receive(:commit_agent_changes)

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("no changed files this iteration")
    end
  end

  describe "no .syrus.yml formatters: key (absent — the safe default)" do
    it "runs no commands at all, even when plugin autofix providers are registered" do
      register_autofix_provider("echo fixed")
      expect(handler).not_to receive(:commit_agent_changes)

      expect { handler.call }.not_to raise_error

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("no formatters: key in .syrus.yml")
      expect(chunks).not_to include("fixed")
    end

    it "no-ops cleanly when no autofix commands are registered either" do
      expect(handler).not_to receive(:commit_agent_changes)

      expect { handler.call }.not_to raise_error

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("no applicable formatters")
    end
  end

  describe "formatters: [] (explicit opt-in to plugin defaults)" do
    it "runs every registered plugin command and commits the result" do
      write_syrus_yml("formatters: []\n")
      initialize_git_workspace("app/models/thing.rb" => "old")
      register_autofix_provider("echo fixed > app/models/thing.rb")
      allow(handler).to receive(:commit_agent_changes).and_call_original

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("$ echo fixed")
      expect_formatted_commit("app/models/thing.rb", "fixed\n")
    end

    it "runs commands from multiple plugins" do
      write_syrus_yml("formatters: []\n")
      register_autofix_provider("echo first")
      register_autofix_provider("echo second")

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("(1/2) $ echo first")
      expect(chunks).to include("(2/2) $ echo second")
    end

    it "passes changed files to plugin formatters" do
      write_syrus_yml("formatters: []\n")
      provider = register_autofix_provider("echo fixed")

      handler.call

      expect(provider.last_context).to have_attributes(
        workspace_path: @ws_path,
        changed_files: %w[app/models/thing.rb]
      )
    end

    it "soft-fails a failing command instead of raising, and still commits" do
      write_syrus_yml("formatters: []\n")
      initialize_git_workspace("app/models/thing.rb" => "old")
      register_autofix_provider("false")
      register_autofix_provider("echo fixed > app/models/thing.rb")
      allow(handler).to receive(:commit_agent_changes).and_call_original

      handler.call

      expect_formatted_commit("app/models/thing.rb", "fixed\n")

      failures = workflow.reload.artifact("format_failures")
      expect(failures).to match(
        [
          {
            "command"     => "false",
            "workdir"     => @ws_path.to_s,
            "exit_status" => 1,
            "timed_out"   => false,
            "duration_s"  => a_value >= 0,
            "output_tail" => "",
            "soft"        => true
          }
        ]
      )
      expect(step.reload.details["format_failures"]).to eq(failures)

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("WARNING (non-fatal): command failed (exit 1): false")
    end

    it "runs commands with workspace-local dependency env, mirroring Prepare" do
      write_syrus_yml("formatters: []\n")
      register_autofix_provider("bundle exec rubocop -a")
      captured_env = nil
      fake_runner = instance_double(ProcessRunner, run: success_result)
      allow(ProcessRunner).to receive(:new).and_call_original
      allow(ProcessRunner).to receive(:new).with(hash_including(kind: "format")) do |**kwargs|
        captured_env = kwargs.fetch(:env)
        fake_runner
      end

      handler.call

      deps = @ws_path.join(".syrus", "deps")
      expect(captured_env).to include(
        "BUNDLE_PATH"       => deps.join("bundle").to_s,
        "BUNDLE_APP_CONFIG" => deps.join("bundle-config").to_s
      )
    end
  end

  describe "explicit .syrus.yml formatters:" do
    it "restores tracked formatter changes outside the Job diff before committing" do
      initialize_git_workspace(
        "app/models/in_diff.rb" => "before\n",
        "app/models/untouched.rb" => "before\n"
      )
      write_syrus_yml(<<~YAML)
        formatters:
          - command: printf 'formatted\\n' > app/models/in_diff.rb; printf 'formatted\\n' > app/models/untouched.rb
            files: "**/*.rb"
      YAML
      allow(handler).to receive(:changed_files).and_return([ "app/models/in_diff.rb" ])

      handler.call

      expect(@ws_path.join("app/models/in_diff.rb").read).to eq("formatted\n")
      expect(@ws_path.join("app/models/untouched.rb").read).to eq("before\n")
      expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
        "[format] reverted 1 formatter change(s) outside this Job's diff: app/models/untouched.rb"
      )
    end

    it "restores an out-of-scope tracked file replaced with a symlink" do
      initialize_git_workspace(
        "app/models/in_diff.rb" => "before\n",
        "app/models/untouched.rb" => "original\n"
      )
      write_syrus_yml(<<~YAML)
        formatters:
          - command: >-
              printf 'formatted\\n' > app/models/in_diff.rb;
              ln -sf in_diff.rb app/models/untouched.rb
            files: "**/*.rb"
      YAML
      allow(handler).to receive(:changed_files).and_return([ "app/models/in_diff.rb" ])

      handler.call

      expect(@ws_path.join("app/models/in_diff.rb").read).to eq("formatted\n")
      expect(@ws_path.join("app/models/untouched.rb")).not_to be_symlink
      expect(@ws_path.join("app/models/untouched.rb").read).to eq("original\n")
      expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
        "[format] reverted 1 formatter change(s) outside this Job's diff: app/models/untouched.rb"
      )
    end

    it "does not log a revert when formatters modify only files in the Job diff" do
      initialize_git_workspace("app/models/in_diff.rb" => "before\n")
      write_syrus_yml(<<~YAML)
        formatters:
          - command: printf 'formatted\\n' > app/models/in_diff.rb
            files: "**/*.rb"
      YAML
      allow(handler).to receive(:changed_files).and_return([ "app/models/in_diff.rb" ])

      handler.call

      expect(@ws_path.join("app/models/in_diff.rb").read).to eq("formatted\n")
      expect(run.reload.job_logs.pluck(:chunk).join("\n")).not_to include("formatter change(s) outside")
    end

    it "keeps renamed files in scope and does not resurrect deleted files" do
      initialize_git_workspace(
        "app/models/old_name.rb" => "before\n",
        "app/models/deleted.rb" => "delete me\n"
      )
      git("-C", @ws_path.to_s, "mv", "app/models/old_name.rb", "app/models/new_name.rb")
      git("-C", @ws_path.to_s, "rm", "app/models/deleted.rb")
      git("-C", @ws_path.to_s, "commit", "-q", "-m", "rename and delete")
      write_syrus_yml(<<~YAML)
        formatters:
          - command: >-
              printf 'formatted\\n' > app/models/new_name.rb;
              printf 'resurrected\\n' > app/models/old_name.rb;
              printf 'resurrected\\n' > app/models/deleted.rb;
              printf 'created\\n' > app/models/formatter_output.rb
            files: "**/*.rb"
      YAML
      allow(handler).to receive(:changed_files).and_return(
        %w[app/models/new_name.rb app/models/deleted.rb]
      )

      handler.call

      expect(@ws_path.join("app/models/new_name.rb").read).to eq("formatted\n")
      expect(@ws_path.join("app/models/old_name.rb")).not_to exist
      expect(@ws_path.join("app/models/deleted.rb")).not_to exist
      expect(@ws_path.join("app/models/formatter_output.rb").read).to eq("created\n")
      expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
        "[format] reverted 2 formatter change(s) outside this Job's diff: " \
          "app/models/deleted.rb, app/models/old_name.rb"
      )
    end

    it "soft-fails when restoring out-of-scope changes fails" do
      initialize_git_workspace(
        "app/models/in_diff.rb" => "before\n",
        "app/models/untouched.rb" => "before\n"
      )
      write_syrus_yml(<<~YAML)
        formatters:
          - command: printf 'formatted\\n' > app/models/in_diff.rb; printf 'formatted\\n' > app/models/untouched.rb
            files: "**/*.rb"
      YAML
      allow(handler).to receive(:changed_files).and_return([ "app/models/in_diff.rb" ])
      allow_any_instance_of(GitRunner).to receive(:run).and_wrap_original do |original, *args, **kwargs|
        if args.first == "restore"
          raise GitRunner::GitError.new(args, 1, "restore failed")
        end

        original.call(*args, **kwargs)
      end

      expect { handler.call }.not_to raise_error
      expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
        "[format] WARNING (non-fatal): could not revert formatter changes outside this Job's diff"
      )
    end

    it "runs a formatter for a file directly inside a double-star pattern's directory" do
      write_syrus_yml(<<~YAML)
        formatters:
          - command: echo frontend-fixed
            files: "app/frontend/**/*.ts"
      YAML
      allow(handler).to receive(:changed_files).and_return([ "app/frontend/index.ts" ])

      handler.call

      expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include("$ echo frontend-fixed")
    end

    it "runs only formatters whose files glob matches the diff, skipping the rest" do
      write_syrus_yml(<<~YAML)
        formatters:
          - command: echo ruby-fixed > app/models/thing.rb
            files: "**/*.rb"
          - command: echo ts-fixed
            files: "**/*.ts"
      YAML
      register_autofix_provider("echo plugin-default")
      initialize_git_workspace("app/models/thing.rb" => "old")
      allow(handler).to receive(:commit_agent_changes).and_call_original

      handler.call

      expect_formatted_commit("app/models/thing.rb", "ruby-fixed\n")

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("$ echo ruby-fixed")
      expect(chunks).not_to include("$ echo ts-fixed")
      expect(chunks).to include("skipped \"echo ts-fixed\" (no matching files changed)")
      expect(chunks).not_to include("plugin-default")
    end

    it "matches Syrus's frontend formatter globs against changed frontend and config files" do
      write_syrus_yml(<<~YAML)
        formatters:
          - command: echo frontend-fixed > app/frontend/routes/Dashboard.tsx
            files:
              - "app/frontend/**/*.{ts,tsx,js,jsx,json,css,md,yml,yaml}"
              - "plugins/*/app/frontend/**/*.{ts,tsx,js,jsx,json,css,md,yml,yaml}"
              - "eslint-rules/**/*.js"
              - "package.json"
              - "package-lock.json"
              - "tsconfig.json"
              - "vite.config.ts"
      YAML
      allow(handler).to receive(:changed_files).and_return(
        [
          "app/frontend/routes/Dashboard.tsx",
          "plugins/demo/app/frontend/index.ts",
          "package.json"
        ]
      )
      initialize_git_workspace("app/frontend/routes/Dashboard.tsx" => "old")
      allow(handler).to receive(:commit_agent_changes).and_call_original

      handler.call

      expect_formatted_commit("app/frontend/routes/Dashboard.tsx", "frontend-fixed\n")

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("$ echo frontend-fixed")
      expect(chunks).not_to include("no applicable formatters")
    end

    it "does not fall back to plugin providers even when every formatter is skipped" do
      write_syrus_yml(<<~YAML)
        formatters:
          - command: echo ts-fixed
            files: "**/*.ts"
      YAML
      register_autofix_provider("echo plugin-default")
      expect(handler).not_to receive(:commit_agent_changes)

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).not_to include("plugin-default")
      expect(chunks).to include("no applicable formatters")
    end

    it "skips a formatter when target health proves the same inputs already passed" do
      write_syrus_yml(<<~YAML)
        formatters:
          - command: echo ruby-fixed
            files: "**/*.rb"
      YAML
      record_target_health("//:format/0")
      expect(handler).not_to receive(:commit_agent_changes)

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).not_to include("$ echo ruby-fixed")
      expect(chunks).to include("skipped //:format/0 (latest target health record passed from previou)")
      expect(workflow.reload.artifact("format_target_health_skips")).to include(
        include("target_label" => "//:format/0", "commit_sha" => "previous123")
      )
    end
  end

  describe "formatters: false" do
    it "disables formatting entirely, including plugin defaults" do
      write_syrus_yml("formatters: false\n")
      register_autofix_provider("echo plugin-default")
      expect(handler).not_to receive(:commit_agent_changes)

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("formatters explicitly disabled")
      expect(chunks).not_to include("plugin-default")
    end

    it "also disables via the YAML off spelling" do
      write_syrus_yml("formatters: off\n")
      register_autofix_provider("echo plugin-default")

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("formatters explicitly disabled")
    end
  end
end
