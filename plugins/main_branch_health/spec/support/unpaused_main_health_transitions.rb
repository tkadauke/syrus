RSpec.shared_examples "unpaused main health transitions" do
  let!(:repair) do
    pending_job = Factories.job_record(
      repository: repository, kind: "direct", issue_number: nil,
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR, issue_title: Job::MAIN_BRANCH_REPAIR_TITLE
    )
    Workflows::MainBranchRepair.instantiate(job: pending_job)
    pending_job
  end

  it "supersedes the pending repair when main becomes healthy" do
    repository.update!(grader_health: "broken", ci_health: "healthy", landing_paused: false)

    described_class.after_success(workflow)

    expect(repair.reload).to have_attributes(state: "closed", closure_reason: "superseded")
  end

  it "leaves the pending repair open when main was already healthy" do
    repository.update!(grader_health: "healthy", ci_health: "healthy", landing_paused: false)

    described_class.after_success(workflow)

    expect(repair.reload).not_to be_closed
    expect(Notification.where(user: user, kind: %w[main_broken main_recovered main_inconclusive])).to be_empty
  end
end
