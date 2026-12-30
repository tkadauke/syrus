require "rails_helper"

RSpec.describe ManualAgenticRun::Budget do
  let(:job) { Factories.job }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "break_glass_repair", agent_provider: "codex") }
  let(:step) { Step.create!(workflow: workflow, kind: "break_glass_repair", position: 0) }
  let(:run) { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: "codex") }
  let(:adapter) do
    AgentProviders.for("codex").new(run: run, workspace: instance_double(WorkflowWorkspace, path: Rails.root),
      parent_session_id: nil)
  end

  def invoke
    adapter.run(prompt: "repair", log_sink: ->(*) { })
  end

  it "caps the provider timeout at the remaining Run time and classifies exhaustion" do
    freeze_time do
      run.update!(started_at: 2.minutes.ago)
      expect(adapter).to receive(:invoke).with(hash_including(timeout: 780)).and_return(double(timed_out: true))
      expect { invoke }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("repair_budget_exhausted")
        expect(error.evidence[:limit]).to eq("time")
      }
    end
  end

  it "refuses to start an expired Run" do
    run.update!(started_at: 15.minutes.ago)
    expect(adapter).not_to receive(:invoke)
    expect { invoke }.to raise_error(Steps::Base::StepFailed)
  end

  it "counts structured calls across invocations, stops the process and fails even on a clean exit" do
    JobLog.append!(run: run, kind: "tool_call", chunk: "earlier call")
    expect(adapter).to receive(:invoke) do |log_sink:, **|
      log_sink.call("tool_call", kind: "tool_result")
      98.times { log_sink.call("call", kind: "tool_call") }
      # The child must still be running at 99 calls. Its output triggers the last one.
      lines = []
      result = ProcessRunner.new(env: {}, command: [ RbConfig.ruby, "-e", "STDOUT.sync = true; puts 'call'; sleep" ],
        mounts: ProcessRunner.probe_mounts, network: "agent", timeout: 5, kill_grace_seconds: 0,
        kind: "agent", run:, on_output_line: ->(line) {
          lines << line.chomp
          log_sink.call(line, kind: :tool_call)
        }).run
      expect(lines).to eq([ "call" ])
      expect(result).to be_stopped
      expect(result).not_to be_timed_out
      double(timed_out: false)
    end
    expect { invoke }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("repair_budget_exhausted")
      expect(error.problem).not_to be_retryable
      expect(error.evidence).to include(limit: "tool_calls", tool_calls: 100)
    }
    expect(run.agent_budget).to be_nil
  end

  it "leaves ordinary manual agents on the normal provider limits" do
    step.update!(kind: "manual_agentic_run")
    expect(adapter).to receive(:invoke).with(hash_including(timeout: AgentInvocation::DEFAULT_TIMEOUT_SECONDS))
    invoke
  end
end
