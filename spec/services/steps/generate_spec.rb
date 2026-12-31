require "rails_helper"
require "tmpdir"

RSpec.describe Steps::Generate do
  let_it_be(:job)      { Factories.job }
  let(:workflow) { job.workflows.last }
  let(:step)     { workflow.steps.first.tap { |s| s.update!(kind: "generate") } }
  let(:run)      { step.runs.first || step.runs.create!(job: job, trigger_kind: workflow.trigger_kind) }
  let(:handler)  { described_class.new(run) }

  around do |ex|
    Dir.mktmpdir("syrus-generate") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    allow(handler).to receive(:workspace).and_return(fake_ws)
    allow(handler).to receive(:commit_agent_changes)
    allow(handler).to receive(:changed_files).and_return(%w[proto/sub/thing.proto])
  end

  def write_syrus_yml(contents)
    @ws_path.join(".syrus.yml").write(contents)
  end

  def prepare_commit
    git = GitRunner.new
    git.run("init", "-q", chdir: @ws_path.to_s)
    git.run("add", ".syrus.yml", chdir: @ws_path.to_s)
    git.run("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "initial", chdir: @ws_path.to_s)
    allow(handler).to receive(:commit_agent_changes).and_call_original
    git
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

  describe "no changed files" do
    it "skips without consulting .syrus.yml" do
      allow(handler).to receive(:changed_files).and_return([])
      write_syrus_yml(<<~YAML)
        generated:
          - command: echo generated
            generates: "lib/thing.rb"
      YAML
      expect(handler).not_to receive(:commit_agent_changes)

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("no changed files this iteration")
    end
  end

  describe "no generated: key configured" do
    it "no-ops cleanly — there is no plugin-provided default" do
      expect(handler).not_to receive(:commit_agent_changes)

      expect { handler.call }.not_to raise_error

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("no applicable generators")
    end
  end

  describe "explicit .syrus.yml generated:" do
    it "runs an entry whose sources glob matches the diff and commits the result" do
      write_syrus_yml(<<~YAML)
        generated:
          - command: mkdir -p lib/proto && echo buf-generated > lib/proto/thing.rb
            sources: "proto/**/*.proto"
            generates: "lib/proto/thing.rb"
      YAML
      git = prepare_commit

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("echo buf-generated")
      expect(git.run("show", "HEAD:lib/proto/thing.rb", chdir: @ws_path.to_s)).to eq("buf-generated\n")
      expect(git.run("log", "-1", "--format=%s", chdir: @ws_path.to_s).strip).to eq("Generate: apply deterministic code generation")
    end

    # Regression: a generator that boots the repository's own app fell back to
    # the worker's real data root, found its checkout inside workflows/<id>/,
    # and failed attributing its subprocesses to a Workflow its test database
    # did not have -- so the generated file stayed stale.
    it "runs each command with a data root whose workflows/ does not contain the checkout" do
      write_syrus_yml(<<~YAML)
        generated:
          - command: printf '%s' "$SYRUS_DATA_ROOT" > data_root.txt
            sources: "proto/**/*.proto"
            generates: "data_root.txt"
      YAML

      handler.call

      data_root = @ws_path.join("data_root.txt").read
      expect(data_root).to be_present
      expect(File.directory?(data_root)).to be(true)
      expect(@ws_path.expand_path.to_s).not_to start_with(File.join(File.expand_path(data_root), "workflows") + "/")
      expect(data_root).to start_with(WorkflowWorkspace.scratch_path_for(workflow).to_s)
    end

    it "keeps generated changes outside the source-file diff" do
      write_syrus_yml(<<~YAML)
        generated:
          - command: mkdir -p lib/proto && printf 'generated\\n' > lib/proto/thing.rb
            sources: "proto/**/*.proto"
            generates: "lib/proto/thing.rb"
      YAML

      handler.call

      expect(@ws_path.join("lib/proto/thing.rb").read).to eq("generated\n")
    end

    it "skips an entry whose sources glob matches nothing in the diff" do
      write_syrus_yml(<<~YAML)
        generated:
          - command: echo graphql-generated
            sources: "graphql/**/*.graphql"
            generates: "lib/graphql_types.rb"
      YAML
      expect(handler).not_to receive(:commit_agent_changes)

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).not_to include("$ echo graphql-generated")
      expect(chunks).to include("skipped \"echo graphql-generated\" (no matching sources changed)")
    end

    it "always runs an entry with no sources configured" do
      write_syrus_yml(<<~YAML)
        generated:
          - command: mkdir -p db && echo schema > db/schema.rb
            generates: "db/schema.rb"
      YAML
      git = prepare_commit

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("echo schema")
      expect(git.run("show", "HEAD:db/schema.rb", chdir: @ws_path.to_s)).to eq("schema\n")
    end

    it "skips codegen_ignore entries entirely, even with a matching sources glob" do
      write_syrus_yml(<<~YAML)
        generated:
          - command: bin/rails db:schema:dump
            sources: "proto/**/*.proto"
            generates: "db/schema.rb"
            codegen_ignore: true
      YAML
      expect(handler).not_to receive(:commit_agent_changes)

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).not_to include("$ bin/rails db:schema:dump")
      expect(chunks).to include("skipped \"bin/rails db:schema:dump\" (codegen_ignore)")
    end

    it "soft-fails a failing command instead of raising, and still commits successful entries" do
      write_syrus_yml(<<~YAML)
        generated:
          - command: echo good > good.rb
            generates: "good.rb"
          - command: exit 1
            sources: "proto/**/*.proto"
            generates: "lib/bad.rb"
      YAML
      git = prepare_commit

      expect { handler.call }.not_to raise_error

      expect(git.run("show", "HEAD:good.rb", chdir: @ws_path.to_s)).to eq("good\n")
      failures = workflow.reload.artifact("generate_failures")
      expect(failures.first).to include("command" => "exit 1", "exit_status" => 1, "soft" => true)
      expect(step.reload.details["generate_failures"]).to eq(failures)
    end

    it "skips a generator when target health proves the same inputs already passed" do
      write_syrus_yml(<<~YAML)
        generated:
          - command: echo buf-generated
            sources: "proto/**/*.proto"
            generates: "lib/proto/thing.rb"
      YAML
      record_target_health("//:generate/0")
      expect(handler).not_to receive(:commit_agent_changes)

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).not_to include("$ echo buf-generated")
      expect(chunks).to include("skipped //:generate/0 (latest target health record passed from previou)")
      expect(workflow.reload.artifact("generate_target_health_skips")).to include(
        include("target_label" => "//:generate/0", "commit_sha" => "previous123")
      )
    end
  end

  describe "landing generation" do
    def git(*args)
      GitRunner.new.run(*args, chdir: @ws_path.to_s).strip
    end

    def trusted_generator(command)
      config = SyrusYml.new({ "generated" => [ { "command" => command, "generates" => "docs/*.md" } ] }.to_yaml).parse
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).with(job).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: config, source: ".syrus.yml", note: nil)
      )
    end

    before do
      allow(handler.workflow).to receive(:trigger_kind).and_return("auto_merge")
      allow(handler).to receive(:commit_agent_changes).and_call_original
      git("init", "-q")
      git("config", "user.name", "Test")
      git("config", "user.email", "test@example.org")
      @ws_path.join("docs").mkdir
      @ws_path.join("app.rb").write("original")
      write_syrus_yml("generated:\n  - command: echo changed > app.rb\n    generates: app.rb\n")
      git("add", ".")
      git("commit", "-qm", "Initial checkout")
    end

    it "uses default-branch commands and commits only their declared output" do
      trusted_generator("echo updated > 'docs/new file.md'")
      handler.call
      expect(git("diff", "--name-only", "HEAD^", "HEAD")).to eq("docs/new file.md")
      expect(@ws_path.join("app.rb").read).to eq("original")
    end

    it "rejects undeclared tracked edits even after a soft command failure" do
      trusted_generator("echo updated > docs/api.md && echo changed > app.rb && exit 1")
      head = git("rev-parse", "HEAD")
      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /undeclared/)
      expect(git("rev-parse", "HEAD")).to eq(head)
      expect(git("diff", "--cached", "--name-only")).to be_empty
    end

    it "rejects undeclared untracked files" do
      trusted_generator("echo changed > extra.rb")
      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /undeclared/)
    end

    it "rejects an undeclared file already staged by a merge train generator" do
      allow(handler.workflow).to receive(:trigger_kind).and_return("merge_train")
      trusted_generator("echo updated > docs/api.md")
      allow(handler).to receive(:run_shell) do
        @ws_path.join("app.rb").write("changed")
        git("add", "app.rb")
      end
      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /undeclared/)
    end

    it "rejects a generator that committed changes itself" do
      trusted_generator("echo updated > docs/api.md")
      allow(handler).to receive(:run_shell) { git("commit", "--allow-empty", "-qm", "Unexpected commit") }
      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /changed HEAD/)
    end

    it "keeps a rejected hook commit out of retries, grading and publication" do
      original = git("rev-parse", "HEAD")
      trusted_generator("mkdir -p docs && echo updated > docs/api.md")
      hook = @ws_path.join(".git/hooks/pre-commit")
      hook.dirname.mkpath
      hook.write("#!/bin/sh\necho changed > app.rb && git add app.rb\n")
      hook.chmod(0o755)
      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /differs from verified/)
      expect(workflow.reload.artifact("pending_landing_generation")).to include("head" => original)
      expect(git("show", "HEAD:app.rb")).to eq("changed")
      expect(git("status", "--porcelain")).to be_empty
      hook.unlink

      retry_handler = described_class.new(run.reload)
      allow(retry_handler.workflow).to receive(:trigger_kind).and_return("auto_merge")
      allow(retry_handler).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, setup: nil, path: @ws_path))
      allow(retry_handler).to receive(:changed_files).and_return(%w[proto/sub/thing.proto])
      expect { retry_handler.call }.to raise_error(Steps::Base::StepFailed, /baseline/)
      allow(retry_handler).to receive(:changed_files).and_return([])
      expect { retry_handler.call }.to raise_error(Steps::Base::StepFailed, /baseline/)

      [ Steps::GraderFanout, Steps::Push, Steps::MergeTrainLand ].each do |downstream|
        expect { downstream.new(run).call }.to raise_error(Steps::Base::StepFailed, /unverified/)
      end

      git("switch", "--detach", original)
      allow(retry_handler).to receive(:changed_files).and_return(%w[proto/sub/thing.proto])
      retry_handler.call
      expect(git("diff", "--name-only", original, "HEAD")).to eq("docs/api.md")
      expect(workflow.reload.artifact("pending_landing_generation")).to be_nil
    end

    it "retries pending generation before fanout even when the collector requests recovery" do
      step.update!(loop_id: SecureRandom.uuid, iteration: 1)
      loop_attributes = { workflow: handler.workflow, loop_id: step.loop_id, iteration: 1 }
      fanout = Step.create!(**loop_attributes, kind: "grader_fanout", position: 101)
      collector = Step.create!(**loop_attributes, kind: "grader_collect", position: 102)
      expect(Steps::GraderCollect.recovery_target_for(collector, target: :iteration)).to eq(fanout)

      trusted_generator("echo changed > extra.rb")
      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /undeclared/)
      expect(Steps::GraderCollect.recovery_target_for(collector, target: :iteration)).to eq(step)
    end

    it "fails closed when the default branch cannot be read" do
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: nil, source: "none", note: nil, outcome: :unavailable)
      )
      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /default.branch/)
      expect(@ws_path.join("app.rb").read).to eq("original")
    end
  end

  describe "generated: false" do
    it "disables codegen entirely" do
      write_syrus_yml("generated: false\n")
      expect(handler).not_to receive(:commit_agent_changes)

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("generated explicitly disabled")
    end

    it "also disables via the YAML off spelling" do
      write_syrus_yml("generated: off\n")

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("generated explicitly disabled")
    end
  end
end
