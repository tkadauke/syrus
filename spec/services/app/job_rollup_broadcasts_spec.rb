require "rails_helper"

RSpec.describe App::JobRollupBroadcasts do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job(repository: repository, user: user) }

  before do
    job
    allow(AppEvents).to receive(:broadcast)
    allow_any_instance_of(Job).to receive(:deliver_app_chat_job_status_updates)
  end

  it "sends the rollup at once outside a coalescing block" do
    described_class.job_updated(job, changed: [ "run.updated" ])

    expect(AppEvents).to have_received(:broadcast)
      .with(hash_including(type: "job.updated", id: job.id, changed: [ "run.updated" ])).once
  end

  it "sends one rollup per Job, with every change, when the block ends" do
    status_deliveries = 0
    allow_any_instance_of(Job).to receive(:deliver_app_chat_job_status_updates) { status_deliveries += 1 }

    described_class.coalescing do
      described_class.job_updated(job, changed: [ "workflow.created", "state" ])
      described_class.chat_status(job)
      described_class.job_updated(job, changed: [ "run.updated", "state" ])
      described_class.chat_status(job)

      expect(AppEvents).not_to have_received(:broadcast)
      expect(status_deliveries).to eq(0)
    end

    expect(AppEvents).to have_received(:broadcast)
      .with(hash_including(type: "job.updated", id: job.id, changed: [ "workflow.created", "state", "run.updated" ])).once
    expect(status_deliveries).to eq(1)
  end

  it "still sends the recorded rollups when the block raises" do
    expect {
      described_class.coalescing do
        described_class.job_updated(job, changed: [ "state" ])
        raise ArgumentError, "boom"
      end
    }.to raise_error(ArgumentError, "boom")

    expect(AppEvents).to have_received(:broadcast).with(hash_including(type: "job.updated", id: job.id)).once
  end

  it "flushes only at the outermost block" do
    described_class.coalescing do
      described_class.coalescing { described_class.job_updated(job, changed: [ "state" ]) }

      expect(AppEvents).not_to have_received(:broadcast)
    end

    expect(AppEvents).to have_received(:broadcast).with(hash_including(type: "job.updated", id: job.id)).once
  end
end
