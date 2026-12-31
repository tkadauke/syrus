require "rails_helper"

RSpec.describe CiRepair::ManualRerun do
  let_it_be(:user) { Factories.user(admin: true, github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:job) do
    Factories.job_record(
      user: user,
      repository: repository,
      state: "implemented",
      branch_name: "syrus/direct-65",
      pr_number: 2265,
      last_ci_handled_sha: sha
    )
  end
  let(:sha) { "2265abcdef000000000000000000000000000000" }
  let(:base_sha) { "baseabcdef000000000000000000000000000000" }
  def stub_checks(*checks)
    stub_request(:get, %r{api\.github\.com/repos/acme/widgets/commits/#{sha}/check-runs(?:\?|\z)})
      .to_return_json(body: { check_runs: checks.map { |check| check.merge(status: "completed") } })
  end

  before do
    stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/2265")
      .to_return_json(body: { head: { sha: }, base: { sha: base_sha } })
    stub_checks(name: "rspec", conclusion: "failure", output: { summary: "1 failure" }, html_url: "https://github.com/acme/widgets/runs/1")
    repository.update!(
      last_health_checked_sha: base_sha,
      last_ci_evaluated_sha: base_sha,
      last_graded_sha: base_sha,
      ci_health: "healthy",
      grader_health: "healthy"
    )
    finish_work_units_for(job)
  end

  def finish_work_units_for(job_record)
    WorkUnit
      .joins(:work_unit_members)
      .where(work_unit_members: { job_id: job_record.id }, state: WorkUnits::Ownership::ACTIVE_STATES)
      .find_each { |unit| unit.mark_terminal!("succeeded") }
  end

  it "reruns CI repair even when the handled SHA already matches" do
    result = described_class.call(
      job: job,
      reason: "JOB-765 CI repair left the head unchanged.",
      instructions: "Inspect why the prior repair produced no diff."
    )

    expect(result.workflow).to have_attributes(job: job, trigger_kind: "ci_failure")
    expect(result.workflow.work_unit).to have_attributes(kind: "ci_failure")
    expect(result.run).to be_present
    expect(job.reload.last_ci_handled_sha).to eq(sha)
    expect(result.cleared_handled_sha).to be true
    expect(result.workflow.artifact("head_sha")).to eq(sha)
    expect(result.workflow.artifact("base_sha")).to eq(base_sha)
    expect(result.workflow.artifact("failed_checks").first).to include("error_context")
    expect(result.workflow.artifact("manual_ci_repair")).to include(
      "reason" => "JOB-765 CI repair left the head unchanged.",
      "instructions" => "Inspect why the prior repair produced no diff.",
      "clear_handled_sha" => true
    )
  end

  it "limits repeated repairs on the same SHA unless explicitly overridden" do
    2.times do
      Workflows::CiFailure.instantiate(job: job, artifacts: { "head_sha" => sha, "failed_checks" => [] })
        .update_columns(state: "succeeded")
    end

    expect {
      described_class.call(job: job, reason: "Try again.")
    }.to raise_error(ArgumentError)

    expect {
      described_class.call(job: job, reason: "Operator inspected the loop.", override_repeated_sha: true)
    }.to change { job.workflows.where(trigger_kind: "ci_failure").count }.by(1)
  end

  it "refuses to enqueue when checks no longer fail" do
    stub_checks(name: "rspec", conclusion: "success")

    expect {
      described_class.call(job: job, reason: "Try again.")
    }.to raise_error(ArgumentError)
    expect(job.reload.pr_checks_state).to eq("passing")
    expect(job.workflows.where(trigger_kind: "ci_failure")).to be_empty
  end

  it "rejects a confirmation-time head change before creating a workflow" do
    expect {
      described_class.call(job: job, reason: "Retry the affected checks.", expected_head_sha: "previous-head")
    }.to raise_error(RepairEligibility::Ineligible)

    expect(job.workflows.where(trigger_kind: "ci_failure")).to be_empty
  end

  it "classifies a pending-action head race as skipped or ineligible" do
    chat_session = ChatSession.create!(user: user, repository: repository)
    group = PendingActionGroup.create_with_members!(
      chat_session: chat_session,
      reason: "Retry checks affected by one provider incident.",
      member_attributes: [ {
        action: "rerun_ci_repair",
        payload: { "job_id" => job.id, "observed_head_sha" => "previous-head", "clear_handled_sha" => true },
        reason: "Retry checks affected by one provider incident."
      } ]
    )

    result = group.confirm_all!(user: user)

    expect(result.applied).to be_empty
    expect(result.skipped_or_ineligible.size).to eq(1)
    expect(result.failed).to be_empty
    expect(group.chat_pending_actions.sole).to have_attributes(state: "failed", execution_status: "rejected")
    expect(group.confirmed_notice).to eq("Batch result: 0 applied, 1 skipped/ineligible, 0 failed.")
    expect(job.workflows.where(trigger_kind: "ci_failure")).to be_empty
  end
end
