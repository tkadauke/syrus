require "rails_helper"

# Host admission books an admitted Run's memory in a process-local registry
# until its processes show up in the measured working set. The perform that
# was admitted releases it however the Run ends, so a booking never outlives
# the RunJob that holds it.
RSpec.describe RunJob, "releasing host-admission memory bookings" do
  let_it_be(:job) { Factories.job }
  let(:workflow) { job.latest_workflow }
  let(:step) { workflow.steps.create!(kind: "grader", position: 90, state: "running", started_at: 1.minute.ago) }
  let(:run) do
    step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
                      state: "running", started_at: 1.minute.ago)
  end

  before do
    RunMemoryBooking.reset!
    workflow.update_columns(state: "running", started_at: 2.minutes.ago)
    allow_any_instance_of(described_class).to receive(:next_inline_run).and_return(nil)
  end

  after { RunMemoryBooking.reset! }

  it "releases the Run's booking once its step returns" do
    allow_any_instance_of(described_class).to receive(:perform_step) { RunMemoryBooking.record!(run.id, 4.gigabytes) }

    described_class.perform_now(run.id)

    expect(RunMemoryBooking.inflight_bookings).to be_empty
  end

  it "releases the Run's booking when its step raises" do
    failure = RuntimeError.new("boom")
    allow_any_instance_of(described_class).to receive(:perform_step) do
      RunMemoryBooking.record!(run.id, 4.gigabytes)
      raise failure
    end
    allow_any_instance_of(described_class).to receive(:handle_failure)
    allow_any_instance_of(described_class).to receive(:workflow_controlled_failure?).and_return(false)

    expect { described_class.perform_now(run.id) }.to raise_error(failure)
    expect(RunMemoryBooking.inflight_bookings).to be_empty
  end
end
