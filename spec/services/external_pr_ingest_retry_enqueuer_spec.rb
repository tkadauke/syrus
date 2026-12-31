require "rails_helper"

RSpec.describe ExternalPrIngestRetryEnqueuer do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  def same_repo_job(state: "implemented")
    Factories.job(
      user: user, repository: repository, issue_number: nil,
      kind: "external_pr", state: "implemented",
      external_pr_number: 55, external_pr_fork: false,
      branch_name: "dependabot/bundler/sqlite3-2.9.4"
    ).tap { |job| job.update!(state: state) unless job.state == state }
  end

  it "rejects non-external_pr Jobs" do
    job = Factories.job_record(repository: repository, kind: "issue", state: "implemented")
    expect(WorkUnits::Ownership.active_for_job?(job)).to be(false)

    expect {
      result = described_class.call(job: job)
      expect(result).not_to be_success
      expect(result.error).to be_present
    }.not_to change { job.workflows.ids.sort }
  end

  it "rejects when a workflow is already active for the Job" do
    job = same_repo_job
    attach_work_unit(Workflow.create!(job: job, trigger_kind: "external_pr_ingest", state: "queued"))

    expect {
      result = described_class.call(job: job)
      expect(result).not_to be_success
      expect(result.error).to be_present
    }.not_to change { job.workflows.ids.sort }
  end

  it "rejects when an active WorkUnit owns the Job even if the workflow is terminal" do
    job = same_repo_job
    workflow = Workflow.create!(job: job, trigger_kind: "external_pr_ingest", state: "failed", finished_at: Time.current)
    attach_work_unit(workflow, state: "running", kind: "external_pr_ingest")

    expect {
      result = described_class.call(job: job)
      expect(result).not_to be_success
      expect(result.error).to be_present
    }.not_to change { job.workflows.ids.sort }
  end

  it "dispatches a fresh external_pr_ingest workflow and returns the Job to :queued after a failed ingest" do
    job = same_repo_job(state: "failed")

    expect {
      result = described_class.call(job: job)
      expect(result).to be_success
      expect(result.workflow.trigger_kind).to eq("external_pr_ingest")
      expect(result.workflow.work_unit).to have_attributes(kind: "external_pr_ingest")
    }.to change { job.workflows.where(trigger_kind: "external_pr_ingest").count }.by(1)
      .and have_enqueued_job(RunJob)

    expect(job.reload.state).to eq("queued")
  end

  it "dispatches a fresh workflow without a state fixup when the fork Job is already :implemented" do
    job = same_repo_job(state: "implemented")

    result = described_class.call(job: job)

    expect(result).to be_success
    expect(job.reload.state).to eq("implemented")
  end
end
