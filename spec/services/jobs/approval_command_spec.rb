require "rails_helper"

RSpec.describe Jobs::ApprovalCommand do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:, auto_merge_enabled: true) }
  let_it_be(:job) { Factories.job_record(user:, repository:, state: "implemented") }

  before do
    allow(Job::ApprovalPropagator).to receive(:approve).and_return(
      Job::ApprovalPropagator::Result.new(message: nil, status: :skipped)
    )
    allow(LandingQueueProcessor).to receive(:try_land!).and_return(nil)
  end

  it "persists one approval and returns the same durable receipt on retry" do
    first = described_class.call(job:, user:)
    second = described_class.call(job: job.reload, user:)

    expect(first.status).to eq(:approved)
    expect(second.status).to eq(:already_applied)
    expect(job.reload).to be_approved
    expect(job.job_approvals.where(user:).count).to eq(1)
    expect(Job::ApprovalPropagator).to have_received(:approve).once
    expect(LandingQueueProcessor).to have_received(:try_land!).once
  end

  # Approving refreshes the Epic's rollup, which locks the Epic row, so the
  # Epic is locked before the Job (NY40). The spec suite raises on the reverse.
  it "approves an Epic child under the Epic-before-Job lock order" do
    epic = Factories.epic(user:, repository:)
    epic.update_columns(state: "in_progress")
    child = Factories.job_record(user:, repository:, epic:, state: "implemented")

    result = described_class.call(job: child, user:)

    expect(result.status).to eq(:approved)
    expect(child.reload).to be_approved
  end

  it "preserves the established validation error for a Job outside implemented state" do
    job.update!(state: "queued")

    expect { described_class.call(job:, user:) }
      .to raise_error(ArgumentError)
  end

  it "lets an admin complete approval for a Job owned by another user" do
    admin = Factories.user(admin: true)

    result = described_class.call(job:, user: admin, perform_side_effects: false)

    expect(result).to have_attributes(status: :approved)
    expect(job.reload).to be_approved
    expect(job.job_approvals.where(user: admin).count).to eq(1)
  end

  it "reconciles a timeout raised after the approval commit as success" do
    lost_response = false
    allow(job).to receive(:reload).and_wrap_original do |original, **kwargs|
      value = original.call(**kwargs)
      if value.approved? && !lost_response
        lost_response = true
        raise ActiveRecord::LockWaitTimeout, "response lost"
      end
      value
    end

    result = described_class.call(job:, user:)

    expect(result.status).to eq(:already_applied)
    expect(result.job).to be_approved
    expect(result.job.job_approvals.where(user:).count).to eq(1)
    expect(LandingQueueProcessor).not_to have_received(:try_land!)
  end

  it "returns a retryable receipt and starts no landing when the row lock times out before commit" do
    allow(job).to receive(:reload).and_call_original
    allow(job).to receive(:reload).with(hash_including(lock: true))
      .and_raise(ActiveRecord::LockWaitTimeout, "lock wait timeout")

    result = described_class.call(job:, user:)

    expect(result).to be_retryable
    expect(Job.find(job.id)).to be_implemented
    expect(job.job_approvals).to be_empty
    expect(LandingQueueProcessor).not_to have_received(:try_land!)
  end

  it "checks auto-merge eligibility after locking and reloading the Job" do
    expect(job.repository).to be_auto_merge_enabled
    # Simulate the repository setting changing while approval waits for the row lock.
    allow(job).to receive(:reload).and_call_original
    allow(job).to receive(:reload).with(hash_including(lock: true)).and_wrap_original do |reload, **options|
      Repository.find(repository.id).update!(auto_merge_enabled: false)
      reload.call(**options)
    end

    expect { described_class.call(job:, user:, require_auto_merge: true) }
      .to raise_error(described_class::AutoMergeDisabled)
    expect(Job.find(job.id)).to be_implemented
    expect(job.job_approvals).to be_empty
    expect(LandingQueueProcessor).not_to have_received(:try_land!)
  end

  # The reviewed revision is checked under the row lock, so a save between the
  # caller reading the Job and the lock cannot put the approval on a diff
  # nobody reviewed (formal/SyrusModel/ReviewRevision.lean).
  describe "expected_revision" do
    it "approves the revision the approver reviewed" do
      result = described_class.call(job:, user:, expected_revision: job.reload.entity_revision)

      expect(result.status).to eq(:approved)
    end

    it "refuses when the Job changed after the approver read it" do
      reviewed = job.reload.entity_revision
      Job.find(job.id).update!(branch_name: "changed-after-review")

      result = described_class.call(job:, user:, expected_revision: reviewed)

      expect(result).to be_stale
      expect(job.reload).to be_implemented
      expect(job.job_approvals).to be_empty
      expect(LandingQueueProcessor).not_to have_received(:try_land!)
    end

    it "still reports a replay of an applied approval as already applied" do
      reviewed = job.reload.entity_revision
      described_class.call(job:, user:)

      expect(described_class.call(job: job.reload, user:, expected_revision: reviewed).status).to eq(:already_applied)
    end
  end

  # Autonomous approvals carry the implementation HEAD their verdict judged.
  # The command rechecks it while holding the Job lock, closing the gap between
  # the MCP tool's early fence and durable approval persistence.
  describe "expected_head" do
    def record_head(sha)
      workflow = job.workflows.create!(trigger_kind: "initial", state: "succeeded")
      step = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded")
      Factories.run(job:, step:, state: "succeeded", head_sha: sha)
    end

    it "approves while the reviewed HEAD is current" do
      record_head("reviewed-head")

      result = described_class.call(job:, user:, expected_head: "reviewed-head")

      expect(result.status).to eq(:approved)
    end

    it "refuses when HEAD changed after the tool fence" do
      record_head("new-head")

      result = described_class.call(job:, user:, expected_head: "reviewed-head")

      expect(result).to be_stale
      expect(job.reload).to be_implemented
      expect(job.job_approvals).to be_empty
    end

    it "reports an applied replay before checking a stale HEAD" do
      described_class.call(job:, user:)
      record_head("new-head")

      result = described_class.call(job: job.reload, user:, expected_head: "reviewed-head")

      expect(result.status).to eq(:already_applied)
      expect(job.job_approvals.where(user:).sole).to be_persisted
    end
  end

  it "does not treat an approval withdrawn by competing feedback as committed" do
    described_class.call(job:, user:, perform_side_effects: false)
    job.reload.unapprove!

    expect(described_class.applied?(job: job.reload, user:)).to be(false)
  end

  it "reuses the evidence row when feedback withdraws approval before a retry" do
    described_class.call(job:, user:, perform_side_effects: false)
    first_approved_at = job.job_approvals.find_by!(user:).approved_at
    job.reload.unapprove!

    result = travel_to(first_approved_at + 1.minute) do
      described_class.call(job: job.reload, user:, perform_side_effects: false)
    end

    expect(result.status).to eq(:approved)
    expect(job.reload).to be_approved
    expect(job.job_approvals.where(user:).count).to eq(1)
    expect(job.job_approvals.find_by!(user:).approved_at).to be > first_approved_at
  end

  it "reads back landing state when automatic landing races the response" do
    allow(LandingQueueProcessor).to receive(:try_land!) do |approved_job|
      approved_job.start_landing!
      approved_job.save!
      nil
    end

    result = described_class.call(job:, user:)

    expect(result.status).to eq(:approved)
    expect(result.job).to be_landing
    expect(job.job_approvals.where(user:).count).to eq(1)
  end
end
