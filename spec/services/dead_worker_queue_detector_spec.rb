require "rails_helper"

RSpec.describe DeadWorkerQueueDetector do
  let_it_be(:job) { Factories.job }
  let(:run) { job.initial_run }

  before do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
    run.update!(state: "queued", started_at: nil)
    allow(InstanceVersion).to receive(:worker_queue_live?) { |queue| queue == "runs" }
  end

  after { clear_solid_queue_test_tables! }

  def ready_job(queue:, target: run, created_at: 10.minutes.ago)
    SolidQueue::Job.create!(
      class_name: "RunJob", queue_name: queue,
      arguments: JSON.generate("arguments" => [ target.id ]),
      created_at: created_at, updated_at: created_at
    ).tap do |queue_job|
      SolidQueue::ReadyExecution.create!(job: queue_job, queue_name: queue, priority: 0, created_at: created_at)
    end
  end

  it "returns bounded repair evidence for an aged queue with no live consumer" do
    ready_job(queue: "worker-gone")

    result = described_class.call(run_ids: [ run.id ]).sole

    expect(result.to_h).to include(
      job_id: job.id, workflow_id: run.workflow.id, run_id: run.id,
      queue_name: "worker-gone", claim_state: "ready", run_state: "queued",
      workflow_affinity_present: false
    )
    expect(result.age_seconds).to be >= 599
  end

  it "excludes new queue rows and queues with live consumers" do
    ready_job(queue: "worker-live", created_at: 1.minute.ago)
    allow(InstanceVersion).to receive(:worker_queue_live?) { |queue| queue.in?(%w[runs worker-live]) }

    expect(described_class.call(run_ids: [ run.id ])).to be_empty
  end

  it "does not classify a shared routing queue as repairable" do
    ready_job(queue: "runs")
    allow(InstanceVersion).to receive(:worker_queue_live?).and_return(false)

    expect(described_class.call(run_ids: [ run.id ])).to be_empty
  end

  it "continues scanning beyond the first 300 healthy queued Runs" do
    attributes = run.attributes.except("id", "created_at", "updated_at")
    Run.insert_all!(301.times.map.with_index do |_, index|
      attributes.merge("created_at" => 20.minutes.ago + index.seconds, "updated_at" => 20.minutes.ago + index.seconds)
    end)
    # Give the stranded Run the last primary key as well as the latest timestamp.
    stranded = Factories.job.initial_run
    stranded.update!(state: "queued", started_at: nil)
    ready_job(queue: "worker-gone", target: stranded)

    expect(described_class.call.sole).to have_attributes(
      run_id: stranded.id, job_id: stranded.job_id, workflow_id: stranded.workflow.id,
      queue_name: "worker-gone", claim_state: "ready", run_state: "queued"
    )
  end
end
