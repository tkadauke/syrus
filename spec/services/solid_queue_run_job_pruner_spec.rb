require "rails_helper"

RSpec.describe SolidQueueRunJobPruner do
  before do
    ensure_solid_queue_test_tables!
  end

  it "preserves a RunJob claimed after matching jobs are selected" do
    run = Factories.run
    queue_job = SolidQueue::Job.create!(
      class_name: "RunJob",
      queue_name: "runs",
      priority: 10,
      arguments: { "arguments" => [ run.id ] },
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago
    )
    SolidQueue::ReadyExecution.create!(
      job: queue_job, queue_name: queue_job.queue_name, priority: queue_job.priority,
      created_at: queue_job.created_at
    ) unless SolidQueue::ReadyExecution.where(job_id: queue_job.id).exists?
    process = SolidQueue::Process.create!(
      hostname: "claiming-worker", kind: "worker", last_heartbeat_at: Time.current,
      metadata: {}, name: "claiming-worker:1", pid: 123, created_at: Time.current
    )
    pruner = described_class.new(run_id: run.id)

    allow(pruner).to receive(:matching_job_ids).and_wrap_original do |method|
      method.call.tap do
        SolidQueue::ReadyExecution.where(job_id: queue_job.id).delete_all
        SolidQueue::ClaimedExecution.create!(job_id: queue_job.id, process_id: process.id, created_at: Time.current)
      end
    end

    expect(pruner.delete_pending!).to eq(0)
    expect(SolidQueue::Job.where(id: queue_job.id)).to exist
    expect(SolidQueue::ClaimedExecution.where(job_id: queue_job.id)).to exist
  end
end
