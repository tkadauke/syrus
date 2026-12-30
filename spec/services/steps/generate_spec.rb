require "rails_helper"
require "tmpdir"

RSpec.describe Steps::Generate do
  let(:job)      { Factories.job }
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
