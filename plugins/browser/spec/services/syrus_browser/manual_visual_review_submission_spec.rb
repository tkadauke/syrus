require "rails_helper"

RSpec.describe ManualVisualReviewSubmission do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  before { clear_enqueued_jobs }

  def stub_visual_review_plan(enabled:)
    enabled ? stub_workflow_judge(step_kind: "visual_review") : stub_no_workflow_judges
  end

  it "dispatches a manual_visual_review workflow for an implemented job" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_record(user: user, repository: repository, state: "implemented")

    result = described_class.call(job: job)

    expect(result).to be_success
    expect(result.workflow.trigger_kind).to eq("manual_visual_review")
    expect(result.workflow.job).to eq(job)
    expect(result.workflow.work_unit).to have_attributes(kind: "manual_visual_review")
    expect(result.run).to be_present
  end

  it "persists focused instructions on the workflow" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_record(user: user, repository: repository, state: "implemented")

    result = described_class.call(job: job, prompt: "Show the menu expanded at mobile width.")

    expect(result).to be_success
    expect(result.workflow.reload.artifact("manual_visual_review_instructions")).to eq("Show the menu expanded at mobile width.")
  end

  it "preserves backward compatibility when instructions are omitted" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_record(user: user, repository: repository, state: "implemented")

    result = described_class.call(job: job)

    expect(result).to be_success
    expect(result.workflow.artifact("manual_visual_review_instructions")).to be_nil
  end

  it "dispatches for an approved job" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_record(user: user, repository: repository, state: "approved")

    result = described_class.call(job: job)

    expect(result).to be_success
  end

  it "rejects a job that is not implemented or approved" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_record(user: user, repository: repository, state: "running")

    result = described_class.call(job: job)

    expect(result).not_to be_success
    expect(job).not_to be_visual_review_runnable
    expect(result).to have_attributes(workflow: nil, run: nil)
    expect(job.workflows.where(trigger_kind: "manual_visual_review")).to be_empty
  end

  it "rejects a job that already has an active run" do
    stub_visual_review_plan(enabled: true)
    job = Factories.job_with_run(user: user, repository: repository, state: "implemented", run_attrs: { state: "running" })

    result = described_class.call(job: job)

    expect(result).not_to be_success
    expect(job.workflows.where(trigger_kind: "manual_visual_review")).to be_empty
  end

  it "rejects when visual review is not configured for the repository" do
    stub_visual_review_plan(enabled: false)
    job = Factories.job_record(user: user, repository: repository, state: "implemented")

    result = described_class.call(job: job)

    expect(result).not_to be_success
    expect(job).to be_visual_review_runnable
    expect(described_class.visual_review_configured?(job)).to be(false)
    expect(result).to have_attributes(workflow: nil, run: nil)
    expect(job.workflows.where(trigger_kind: "manual_visual_review")).to be_empty
  end
end
