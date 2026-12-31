require "rails_helper"

# The approve action, the Review workspace and the "awaiting approval"
# filter preset all ask Jobs::Approvable which Jobs can be approved, so they
# must agree Job for Job.
RSpec.describe Jobs::Approvable do
  # The first user created is promoted to admin; take that slot so the
  # owner and the other reviewer are ordinary users.
  let_it_be(:bootstrap_admin) { Factories.user }
  let_it_be(:owner) { Factories.user }
  let_it_be(:other) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner, auto_merge_enabled: true) }

  def implemented(**attrs)
    Factories.job_record(user: owner, repository:, state: "implemented").tap { |job| job.update_columns(attrs) if attrs.any? }
  end

  it "counts work in flight as no reason to hide a Job" do
    job = implemented
    WorkUnit.new(
      work_intent: WorkIntent.create!(kind: "rebase", state: "requested", repository:, scope_type: "job", scope_id: job.id),
      kind: "rebase", state: "blocked", repository:, scope_type: "job", scope_id: job.id,
      workflow: Workflow.create!(job:, trigger_kind: "rebase", state: "queued")
    ).tap(&:save!).work_unit_members.create!(job:, role: "primary")

    expect(described_class.awaiting_approval_by(owner)).to include(job)
    expect(described_class.approvable_by?(job, owner)).to be(true)
  end

  it "leaves out paused, investigation and non-auto-merge Jobs, in the list and in the check" do
    paused = implemented(manual_paused: true)
    investigation = implemented(investigation: true)
    manual_repo = Factories.repository(user: owner, auto_merge_enabled: false)
    no_auto_merge = Factories.job_record(user: owner, repository: manual_repo, state: "implemented")
    job_auto_merge = Factories.job_record(user: owner, repository: manual_repo, state: "implemented")
    job_auto_merge.update_columns(auto_merge_enabled: true)

    listed = described_class.awaiting_approval_by(owner)
    expect(listed).to include(job_auto_merge)
    expect(listed).not_to include(paused, investigation, no_auto_merge)
    [ paused, investigation, no_auto_merge ].each { |job| expect(described_class.approvable_by?(job, owner)).to be(false) }
    expect(described_class.approvable_by?(no_auto_merge, owner, require_auto_merge: false)).to be(true)
  end

  it "applies the creator rule and drops a Job once the user's approval is current" do
    job = implemented
    expect(described_class.awaiting_approval_by(other)).to include(job)

    job.update_columns(owner_user_id: other.id)
    expect(described_class.awaiting_approval_by(owner)).not_to include(job)
    expect(described_class.approvable_by?(job, owner)).to be(false)

    JobApproval.create!(job:, user: other, approved_at: 1.minute.ago)
    expect(described_class.awaiting_approval_by(other)).not_to include(job)

    job.update_columns(approval_withdrawn_at: Time.current)
    expect(described_class.awaiting_approval_by(other)).to include(job)
  end

  it "agrees with the approve action Job for Job" do
    allow(Job::ApprovalPropagator).to receive(:approve).and_return(Job::ApprovalPropagator::Result.new(message: nil, status: :skipped))
    allow(LandingQueueProcessor).to receive(:try_land!).and_return(nil)
    accepted = implemented
    refused = implemented(manual_paused: true)

    expect(described_class.awaiting_approval_by(owner)).to include(accepted)
    expect(Jobs::ApprovalCommand.call(job: accepted, user: owner, require_auto_merge: true, perform_side_effects: false).status).to eq(:approved)
    expect(described_class.awaiting_approval_by(owner)).not_to include(refused)
    expect { Jobs::ApprovalCommand.call(job: refused, user: owner, require_auto_merge: true, perform_side_effects: false) }
      .to raise_error(ArgumentError, "approval is not permitted")
  end
end
