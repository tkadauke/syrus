require "rails_helper"

# Run execution is fenced by an attempt counter (decided: attempt fencing).
# Recovery requeues a Run whose worker looks dead; if that worker was only
# stalled -- a long GC, a network partition, a laptop asleep -- it resumed and
# carried on (commit, push, call GitHub), because ensure_run_still_active!
# only refused terminal records and a requeued Run is queued, not terminal.
RSpec.describe "Run execution fencing" do
  let_it_be(:job) { Factories.job }
  let(:workflow) { job.latest_workflow }
  let(:step) { workflow.steps.create!(kind: "manual", position: 99, state: "running", started_at: 1.minute.ago) }
  let(:run) do
    step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
                      state: "running", started_at: 1.minute.ago, execution_attempt: 1, prompt: "Check the branch")
  end
  before { workflow.update_columns(state: "running", started_at: 2.minutes.ago) }

  def checkpoint!
    handler = Steps::Manual.new(run)
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow))
    allow(handler).to receive(:head_sha).and_return("head")
    provider = AgentProviders.for(run.agent_provider)
    allow_any_instance_of(provider).to receive(:invoke) { throw :agent_started, :started }
    catch(:agent_started) { handler.call }
  end

  it "lets the executor that holds the current attempt continue" do
    run.claimed_execution_attempt = 1

    expect(checkpoint!).to eq(:started)
  end

  it "stops a stalled executor once its Run was requeued" do
    run.claimed_execution_attempt = 1
    Run.where(id: run.id).update_all(state: "queued")

    expect { checkpoint! }.to raise_error(Steps::Base::RunEndedExternally)
  end

  it "stops a stalled executor once another worker claimed its Run again" do
    run.claimed_execution_attempt = 1
    Run.where(id: run.id).update_all(execution_attempt: 2)

    expect { checkpoint! }.to raise_error(Steps::Base::RunEndedExternally)
  end

  it "leaves a Run this process never claimed to the terminal check alone" do
    Run.where(id: run.id).update_all(state: "queued")

    expect(checkpoint!).to eq(:started)
  end

  it "increments the attempt and records what this executor claimed" do
    queued = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
    queued.update_columns(execution_attempt: 3)
    step.update_columns(state: "queued", started_at: nil)
    allow(Steps::Manual).to receive(:new).and_wrap_original do |original, claimed|
      original.call(claimed).tap do |handler|
        allow(handler).to receive(:call) { throw :claimed, claimed.claimed_execution_attempt }
      end
    end

    attempt = catch(:claimed) { RunJob.perform_now(queued.id) }

    expect(queued.reload).to have_attributes(state: "running", execution_attempt: 4)
    expect(attempt).to eq(queued.execution_attempt)
  end
end
