require "rails_helper"

RSpec.describe MaintenanceTasks::Definitions::JobClosureReasonBackfill do
  let(:definition) { described_class.new }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:task) { OpenStruct.new(checkpoint: {}, current_step_key: nil, current_step_title: nil) }

  it "maps legacy reasons and duplicate references in primary-key order" do
    no_change = Factories.job_record(user:, repository:, state: "closed", closure_reason: "no_changes")
    merged = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_approved", landed_sha: "abc")
    canonical = Factories.job_record(user:, repository:)
    duplicate = Factories.job_record(user:, repository:, state: "closed", closure_reason: "cancelled", canonical_job: canonical)

    result = definition.perform_batch(task)

    expect(result.failed).to eq(0)
    expect(no_change.reload.closure_reason).to eq("not_needed")
    expect(merged.reload.closure_reason).to eq("pr_merged")
    expect(duplicate.reload.closure_reason).to eq("duplicate")
    expect(task.checkpoint.fetch("after_id")).to be >= duplicate.id
  end

  it "is idempotent after its checkpoint reaches the end" do
    job = Factories.job_record(user:, repository:, state: "closed", closure_reason: "no_changes")

    definition.perform_batch(task)
    second = definition.perform_batch(task)

    expect(second.processed).to eq(0)
    expect(job.reload.closure_reason).to eq("not_needed")
  end
end
