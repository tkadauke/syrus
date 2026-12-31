require "rails_helper"
require "tmpdir"

RSpec.describe IsolatedReproRecorder do
  let_it_be(:repository) { Factories.repository }
  let_it_be(:job) { Factories.job(repository: repository) }
  let(:workflow) { job.workflows.last }
  let(:git) { GitRunner.new }
  let(:sha) { git.run("rev-parse", "HEAD", chdir: @ws_path.to_s).strip }

  def commit
    git.run("-c", "user.name=Spec", "-c", "user.email=spec@example.test", "commit", "--allow-empty", "-m", "test", chdir: @ws_path.to_s)
  end

  let!(:grader_step) do
    Step.create!(
      workflow: workflow, kind: "grader", position: 50, iteration: 1, state: "failed",
      details: { "name" => "rspec", "required" => true, "command" => "bundle exec rspec" }
    )
  end
  let!(:grader_run) { grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed", iteration: 1) }

  let!(:fix_step) { Step.create!(workflow: workflow, kind: "landing_fix", position: 51, iteration: 1) }
  let(:fix_run) { fix_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: 1) }

  let(:provider) do
    Module.new do
      class << self
        attr_accessor :recorded_args
      end

      define_singleton_method(:failed_test_cases) do |run:, grader_name:|
        [ { "suite_name" => "spec/foo_spec.rb", "name" => "does the thing" } ]
      end

      define_singleton_method(:record_isolated_repro!) do |**kwargs|
        self.recorded_args = kwargs
        nil
      end
    end
  end

  around do |example|
    Dir.mktmpdir("syrus-isolated-repro") do |dir|
      @ws_path = Pathname.new(dir)
      example.run
    end
  end

  before do
    git.run("init", "-q", chdir: @ws_path.to_s)
    commit
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, sha)
    allow(WorkflowWorkspace).to receive(:path_for).and_call_original
    allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(@ws_path)
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])
    focused_provider = Module.new do
      define_singleton_method(:isolated_command_for) do |grader_name:, grader_command:, test_case:|
        "bundle exec rspec spec/foo_spec.rb -e 'does the thing'"
      end
    end
    allow(Syrus::Plugin::Dispatch).to receive(:call).and_call_original
    allow(Syrus::Plugin::Dispatch).to receive(:call)
      .with(:ecosystem, :focused_tests, kind_of(Syrus::Plugin::Context::GraderContext))
      .and_return("bundle exec rspec spec/foo_spec.rb -e 'does the thing'")
    result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    capture = ProcessRunner::CaptureResult.new(
      result: result, stdout: "1 example, 0 failures", stderr: "",
      stdout_truncated: false, stderr_truncated: false
    )
    allow_any_instance_of(ProcessRunner).to receive(:capture).and_return(capture)
  end

  def call(**overrides)
    described_class.call(
      run: fix_run,
      grader_name: "rspec",
      suite_name: "spec/foo_spec.rb",
      name: "does the thing",
      reproduced: false,
      command: "bundle exec rspec spec/foo_spec.rb -e 'does the thing'",
      output: "1 example, 0 failures",
      exit_status: 0,
      **overrides
    )
  end

  it "records a valid pre-fix same-SHA non-reproduction and returns the evidence" do
    result = call

    expect(result).to be_ok
    expect(provider.recorded_args).to include(
      repository: repository,
      grader_name: "rspec",
      suite_name: "spec/foo_spec.rb",
      name: "does the thing",
      sha: sha,
      reproduced: false,
      command: "bundle exec rspec spec/foo_spec.rb -e 'does the thing'",
      output: "1 example, 0 failures",
      exit_status: 0
    )
    expect(result.evidence).to include(sha: sha, reproduced: false)
  end

  it "rejects a repro attempt whose workspace HEAD no longer matches the graded SHA (e.g. after a fix commit)" do
    commit

    result = call

    expect(result).not_to be_ok
    expect(result.error).to match(/no longer matches the last graded SHA/)
    expect(provider.recorded_args).to be_nil
  end

  it "rejects when there is no known failing SHA recorded for the workflow yet" do
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, nil)

    result = call

    expect(result).not_to be_ok
    expect(result.error).to match(/no known failing grade SHA/)
    expect(provider.recorded_args).to be_nil
  end

  it "rejects a test that is not among the grader's currently failing tests" do
    result = call(name: "an entirely different example")

    expect(result).not_to be_ok
    expect(result.error).to match(/not among the currently failing tests/)
    expect(provider.recorded_args).to be_nil
  end

  it "rejects when no failed grader Step matches the given grader_name" do
    result = call(grader_name: "eslint")

    expect(result).not_to be_ok
    expect(result.error).to match(/no failed grader Step named "eslint"/)
  end

  it "accepts a blank command because Syrus derives the trusted command" do
    result = call(command: "   ")

    expect(result).to be_ok
    expect(provider.recorded_args[:command]).to eq("bundle exec rspec spec/foo_spec.rb -e 'does the thing'")
  end

  it "rejects an unrelated successful command" do
    result = call(command: "true", output: "", exit_status: 0)

    expect(result).not_to be_ok
    expect(result.error).to match(/does not match the Syrus-derived/)
    expect(provider.recorded_args).to be_nil
  end


  it "rejects an agent result that disagrees with the independently observed exit status" do
    result_status = ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
    )
    capture = ProcessRunner::CaptureResult.new(
      result: result_status, stdout: "1 failure", stderr: "",
      stdout_truncated: false, stderr_truncated: false
    )
    allow_any_instance_of(ProcessRunner).to receive(:capture).and_return(capture)

    result = call

    expect(result).not_to be_ok
    expect(result.error).to match(/reproduced result does not match/)
    expect(provider.recorded_args).to be_nil
  end
end
