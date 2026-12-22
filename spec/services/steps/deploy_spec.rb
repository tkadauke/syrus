require "rails_helper"
require "tmpdir"

RSpec.describe Steps::Deploy do
  let(:job)      { Factories.job }
  let(:workflow) { Workflows::Deploy.instantiate(job: job) }
  let(:step)     { workflow.steps.find_by!(kind: "deploy") }
  let(:run)      { step.runs.first || step.runs.create!(job: job, trigger_kind: workflow.trigger_kind) }
  let(:handler)  { described_class.new(run) }

  around do |ex|
    Dir.mktmpdir("syrus-deploy") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    allow(handler).to receive(:workspace).and_return(fake_ws)
  end

  it "runs the configured deploy.run command" do
    File.write(@ws_path.join(".syrus.yml"), <<~YAML)
      deploy:
        run: echo deploying now
    YAML

    handler.call

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("$ echo deploying now")
    expect(chunks).to include("deploying now")
    expect(chunks).to include("deploy command completed successfully")
    expect(step.reload.details.to_h["deploy_failure"]).to be_nil
    expect(workflow.reload.artifact("deploy_failure")).to be_nil
  end

  it "raises StepFailed and records deploy_failure when the command fails" do
    File.write(@ws_path.join(".syrus.yml"), <<~YAML)
      deploy:
        run: exit 3
    YAML

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /deploy command failed \(exit 3\)/)

    failure = step.reload.details["deploy_failure"]
    expect(failure).to include("command" => "exit 3", "exit_status" => 3)
    expect(workflow.reload.artifact("deploy_failure")).to include("command" => "exit 3")
  end

  it "passes the default 15 minute timeout to the process runner" do
    File.write(@ws_path.join(".syrus.yml"), "deploy:\n  run: echo hi\n")
    timeouts = []
    allow(ProcessRunner).to receive(:new).and_wrap_original do |orig, **kw|
      timeouts << kw[:timeout] if kw[:kind] == "deploy"
      orig.call(**kw)
    end

    handler.call

    expect(timeouts).to eq([ 900 ])
  end

  it "uses deploy.timeout_minutes and records timed_out with the configured limit" do
    File.write(@ws_path.join(".syrus.yml"), "deploy:\n  run: sleep 5\n  timeout_minutes: 7\n")
    result = instance_double(ProcessRunner::Result, success?: false, timed_out: true, timed_out?: true,
      exit_status: nil, stopped?: false, operator_killed?: false, aliveness_failed?: false, duration_s: 420.0)
    runner = instance_double(ProcessRunner, run: result)
    timeouts = []
    allow(ProcessRunner).to receive(:new).and_wrap_original do |orig, **kw|
      next orig.call(**kw) unless kw[:kind] == "deploy"

      timeouts << kw[:timeout]
      runner
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /timed out after 420s/)

    expect(timeouts).to eq([ 420 ])
    failure = step.reload.details["deploy_failure"]
    expect(failure).to include("timed_out" => true, "timeout_s" => 420)
    expect(workflow.reload.artifact("deploy_failure")).to include("timeout_s" => 420)
  end

  it "raises StepFailed when .syrus.yml has no deploy: block configured" do
    File.write(@ws_path.join(".syrus.yml"), "grade: []\n")

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /no deploy\.run command configured/)
  end

  it "raises StepFailed when .syrus.yml is missing entirely" do
    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /no \.syrus\.yml found/)
  end

  it "raises StepFailed when .syrus.yml fails to parse" do
    File.write(@ws_path.join(".syrus.yml"), "deploy: [not, a, mapping]\n")

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /\.syrus\.yml could not be parsed/)
  end

  it "fails the step when deploy.credentials is configured but no plugin provides credential leases" do
    File.write(@ws_path.join(".syrus.yml"), <<~YAML)
      deploy:
        run: echo hi
        credentials:
          - credential: asc-token
            type: credential_store.generic
            env: ASC_TOKEN
    YAML
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:step_environment).and_return([])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /no enabled plugin provides credential leases/)
  end
end
