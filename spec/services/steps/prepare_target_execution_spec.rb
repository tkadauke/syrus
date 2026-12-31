# frozen_string_literal: true

require "rails_helper"

RSpec.describe Steps::PrepareTargetExecution do
  def run_grader(label, command)
    details = {
      "name" => "tests", "command" => "true",
      "prepare_targets" => [ { "target_label" => label, "commands" => [ command ] } ]
    }
    job = Factories.job_with_run(step_attrs: { kind: "grader", details: details }, run_attrs: { state: "running" })
    run = job.runs.sole
    handler = Steps::Grader.new(run)
    Dir.mktmpdir do |dir|
      GitRunner.new.run("init", chdir: dir)
      allow(handler).to receive(:workspace).and_return(prepared_step_workspace(run.step.workflow, path: Pathname.new(dir)))
      handler.call
    end
  end

  # A bare StepFailed inside the mixin raised NameError and hid the command failure.
  it "reports a failed prepare target command as a step failure" do
    expect { run_grader("//web:prepare", "exit 1") }.to raise_error(Steps::Base::StepFailed) do |error|
      expect(error.problem.code).to eq("prepare_install_failed")
      expect(error.evidence).to include("prepare_target" => "//web:prepare", exit_status: 1)
    end
  end

  it "declares a missing tool on the worker as a worker environment gap" do
    # No diagnostic text is needed to identify the absent program.
    command = "syrus_missing_xcodegen generate 2>/dev/null"
    allow(ProcessRunner).to receive(:new).and_call_original

    expect { run_grader("//ios:prepare", command) }.to raise_error(Steps::Base::StepFailed) do |error|
      expect(error.problem.code).to eq("worker_environment_missing")
      expect(error.evidence).to include("prepare_target" => "//ios:prepare", missing_name: "syrus_missing_xcodegen")
    end

    expect(ProcessRunner).to have_received(:new).with(hash_including(command: array_including("probe", "syrus_missing_xcodegen")))
  end
end
