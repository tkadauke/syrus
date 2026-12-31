require "rails_helper"

RSpec.describe RunHostAdmissionAttribution do
  let_it_be(:job) { Factories.job_with_run }
  let_it_be(:run) { job.runs.sole }
  let(:workflow) { run.step.workflow }
  let(:artifact) do
    {
      "run_id" => run.id,
      "action" => "defer",
      "reason" => "host_resource_semaphore_busy"
    }
  end

  it "attributes matching host-admission evidence to a queued run" do
    workflow.update!(artifacts: { "run_host_admission" => artifact })

    expect(described_class.for(run)).to eq(artifact)
  end

  it "does not attribute evidence recorded for another run" do
    workflow.update!(artifacts: {
      "run_host_admission" => artifact.merge("run_id" => run.id + 1)
    })

    expect(described_class.for(run)).to be_nil
  end

  it "does not expose stale evidence after the run leaves the queue" do
    workflow.update!(artifacts: { "run_host_admission" => artifact })
    run.update_columns(state: "running")

    expect(described_class.for(run.reload)).to be_nil
  end

  it "ignores malformed workflow evidence" do
    workflow.update!(artifacts: { "run_host_admission" => "unavailable" })

    expect(described_class.for(run)).to be_nil
  end

  it "returns nil when no run is provided" do
    expect(described_class.for(nil)).to be_nil
  end
end
