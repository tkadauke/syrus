require "rails_helper"

RSpec.describe MobileDevices::NotificationActionContract do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }

  def notification_for(job, **attributes)
    Notification.create!({
      user: user,
      job: job,
      kind: "job_implemented",
      body: "Ready",
      target_path: "/jobs/#{job.id}"
    }.merge(attributes))
  end

  it "offers navigation and confirmation-only approval using the web predicates" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented", pr_number: 12)

    contract = described_class.new(notification_for(job)).as_json

    expect(contract[:version]).to eq(1)
    expect(contract[:category]).to eq("SYRUS_ACTIONS_V1_OPEN_JOB_VIEW_PR_APPROVE")
    expect(contract[:actions]).to include(
      { id: "open_job", entity_id: job.id.to_s, target: "/jobs/#{job.id}" },
      { id: "view_pr", entity_id: job.id.to_s, target: "https://github.com/#{repository.slug}/pull/12" },
      { id: "approve", entity_id: job.id.to_s }
    )
  end

  it "does not advertise approval after the Job state changes" do
    job = Factories.job_record(user: user, repository: repository, state: "approved", pr_number: 12)

    action_ids = described_class.new(notification_for(job)).as_json[:actions].pluck(:id)

    expect(action_ids).to eq(%w[open_job view_pr])
  end

  it "offers review but not execution actions to an eligible repository writer" do
    writer = Factories.user
    RepositoryMembership.create!(repository: repository, user: writer, role: "write")
    job = Factories.job_record(user: user, repository: repository, state: "implemented", pr_number: 12)

    action_ids = described_class.new(notification_for(job), user: writer).as_json[:actions].pluck(:id)

    expect(action_ids).to include("approve")
    expect(action_ids).not_to include("retry")
  end

  it "offers retry only while the web retry predicate is eligible" do
    job = Factories.job_with_run(
      user: user,
      repository: repository,
      state: "failed",
      workflow_attrs: { state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago },
      step_attrs: { state: "failed" },
      run_attrs: { state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago }
    )

    action_ids = described_class.new(notification_for(job, kind: "job_failed")).as_json[:actions].pluck(:id)
    expect(action_ids).to include("retry")

    job.update_columns(state: "approved", approved_at: Time.current, approved_via: "operator")
    job.latest_workflow.update_columns(cleaned_up_at: Time.current)
    action_ids = described_class.new(notification_for(job.reload, kind: "job_failed")).as_json[:actions].pluck(:id)
    expect(action_ids).not_to include("retry")
  end

  it "does not advertise actions to a user who can no longer see the Job" do
    other_user = Factories.user
    job = Factories.job_record(user: other_user, repository: Factories.repository(user: other_user), state: "implemented")

    expect(described_class.new(notification_for(job), user: user).as_json).to be_nil
  end
end
