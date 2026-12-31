require "rails_helper"

RSpec.describe ChatFeedbackSubmission do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  before { clear_enqueued_jobs }

  it "unapproves the job when it is in approved state" do
    job = Factories.job_record(user: user, repository: repository, state: "approved", approved_at: Time.current)

    result = described_class.call(job: job, feedback: "Needs another pass.", allowed_states: %w[implemented approved])

    expect(result).to be_success
    expect(job.reload).to be_implemented
    expect(job.approved_at).to be_nil
  end

  it "leaves an implemented job in implemented state" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented")

    result = described_class.call(job: job, feedback: "One more thing.", allowed_states: %w[implemented approved])

    expect(result).to be_success
    expect(result.workflow.work_unit).to have_attributes(kind: "chat_feedback")
    expect(job.reload).to be_implemented
  end

  it "preempts landing and withdraws approval before accepting feedback" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    job.approve!(via: "operator")
    job.start_landing!
    job.save!
    landing = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: job)
    landing.update_columns(state: "running", started_at: 1.minute.ago)
    landing.work_unit.update_columns(state: "running")

    result = described_class.call(job: job, feedback: "This revision needs another fix.", allowed_states: %w[implemented approved])

    expect(result).to be_success
    expect(job.reload).to be_implemented
    expect(job.approved_at).to be_nil
    expect(landing.reload).to be_cancelled
    expect(result.workflow).to have_attributes(trigger_kind: "chat_feedback")
  end

  it "returns an error for a job in a disallowed state" do
    job = Factories.job_record(user: user, repository: repository, state: "queued")

    result = described_class.call(job: job, feedback: "Can't touch this.", allowed_states: %w[implemented approved])

    expect(result).not_to be_success
    expect(result.error).to include("queued jobs are not actionable")
  end

  it "rejects duplicate chat feedback through WorkUnit ownership" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    WorkUnits::Launcher.instantiate(kind: "chat_feedback", job: job)

    result = described_class.call(job: job, feedback: "One more thing.", allowed_states: %w[implemented approved])

    expect(result).not_to be_success
    expect(result.error).to eq("a chat_feedback workflow is already queued or running for this job")
  end

  it "still rejects duplicate chat feedback when a conflicting WorkUnit slips past the active-unit precheck" do
    # the precheck above is a plain unlocked SELECT with a TOCTOU
    # gap. Simulate it losing the race (returning false even though a
    # conflicting WorkUnit already exists) and confirm WorkUnits::Launcher
    # itself still refuses to materialize a second Workflow.
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    existing = WorkUnits::Launcher.instantiate(kind: "chat_feedback", job: job)
    allow(WorkUnits::Ownership).to receive(:active_for_job_kind?).and_return(false)

    result = described_class.call(job: job, feedback: "One more thing.", allowed_states: %w[implemented approved])

    expect(result).not_to be_success
    expect(result.error).to eq("a chat_feedback workflow is already queued or running for this job")
    expect(job.workflows.where(trigger_kind: "chat_feedback").count).to eq(1)
    expect(existing.work_unit.reload).to be_active
  end

  it "dismisses the captured GitHub review even after clearing approval evidence" do
    user.update!(github_token: "ghp_test")
    repository.update!(approval_propagates_to_github: true)
    job = Factories.job_record(
      user: user, repository: repository, pr_number: 7,
      state: "approved", approved_at: Time.current,
      approval_evidence: { "github_review_id" => 999 }
    )

    dismissal = stub_request(:put, "https://api.github.com/repos/#{repository.slug}/pulls/7/reviews/999/dismissals")
      .to_return(body: "{}", headers: { "Content-Type" => "application/json" })

    result = described_class.call(job: job, feedback: "Review this again.", allowed_states: %w[implemented approved])

    expect(result).to be_success
    expect(job.reload.approval_evidence).to be_blank
    expect(dismissal).to have_been_requested
  end

  it "unapproves before dispatching the workflow so may_unapprove? cannot silently no-op" do
    job = Factories.job_record(
      user: user, repository: repository,
      state: "approved", approved_at: Time.current
    )
    allow(Job::ApprovalPropagator).to receive(:dismiss)

    state_at_dispatch = nil
    allow(StepDispatcher).to receive(:start_workflow) { state_at_dispatch = job.reload.state }

    described_class.call(job: job, feedback: "Please fix.", allowed_states: %w[implemented approved])

    expect(state_at_dispatch).to eq("implemented")
  end

  it "does not call dismiss when the job is not approved" do
    job = Factories.job_record(user: user, repository: repository, state: "implemented")

    user.update!(github_token: "ghp_test")
    repository.update!(approval_propagates_to_github: true)
    job.update!(pr_number: 7, approval_evidence: { "github_review_id" => 999 })

    result = described_class.call(job: job, feedback: "One more thing.", allowed_states: %w[implemented approved])

    expect(result).to be_success
    expect(WebMock).not_to have_requested(:put, %r{/reviews/\d+/dismissals})
  end

  describe "media" do
    let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

    def whiteboard_snapshot
      Whiteboard::Snapshot.create!(
        chat_session: chat_session,
        name: "My snapshot",
        scene_json: { "elements" => [ { "id" => "abc" } ], "appState" => {} },
        snapshot_kind: "manual",
        element_count: 1
      )
    end

    it "attaches referenced media to the job before dispatching the workflow" do
      job = Factories.job_record(user: user, repository: repository, state: "implemented")
      snapshot = whiteboard_snapshot

      result = described_class.call(
        job: job, feedback: "See the attached whiteboard.", allowed_states: %w[implemented approved],
        chat_session: chat_session, media: [ "snapshot:#{snapshot.id}" ]
      )

      expect(result).to be_success
      expect(job.job_attachments.count).to eq(1)
      expect(job.job_attachments.first).to have_attributes(kind: "pending_snapshot", source_url: "snapshot:#{snapshot.id}")
    end

    it "does not attach media when the job state rejects the feedback" do
      job = Factories.job_record(user: user, repository: repository, state: "queued")
      snapshot = whiteboard_snapshot

      result = described_class.call(
        job: job, feedback: "See the attached whiteboard.", allowed_states: %w[implemented approved],
        chat_session: chat_session, media: [ "snapshot:#{snapshot.id}" ]
      )

      expect(result).not_to be_success
      expect(job.job_attachments).to be_empty
    end

    it "does nothing when media is blank" do
      job = Factories.job_record(user: user, repository: repository, state: "implemented")

      result = described_class.call(job: job, feedback: "One more thing.", allowed_states: %w[implemented approved], chat_session: chat_session, media: [])

      expect(result).to be_success
      expect(job.job_attachments).to be_empty
    end

    it "does nothing when chat_session is not provided" do
      job = Factories.job_record(user: user, repository: repository, state: "implemented")

      result = described_class.call(job: job, feedback: "One more thing.", allowed_states: %w[implemented approved], media: [ "snapshot:1" ])

      expect(result).to be_success
      expect(job.job_attachments).to be_empty
    end
  end
end
