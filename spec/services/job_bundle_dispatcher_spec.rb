require "rails_helper"

RSpec.describe JobBundleDispatcher do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }

  def approved_job(issue_number, priority: "medium", parent_job: nil)
    Factories.job_record(
      user: user, repository: repository,
      issue_number: issue_number, state: "approved", priority: priority,
      pr_number: 500 + issue_number, branch_name: "syrus/issue-#{issue_number}",
      parent_job: parent_job
    )
  end

  before do
    Feature.create!(slug: "epicless_job_bundling", category: "Labs", name: "Epicless Job bundling", enabled: true)
    allow(StepDispatcher).to receive(:start_workflow)
  end

  # Regression: bundle dispatch, like Epic merge trains, launched without
  # consulting runaway protection, so a runaway-protected member whose bundle
  # failed and deferred it back to :approved was relaunched indefinitely.
  describe "runaway protection" do
    def fail_bundle_for!(members, created_at:)
      train = MergeTrain.create!(repository: repository, base_branch: repository.default_branch, priority: "medium",
                                 state: "failed", failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
                                 failure_reason: "merge_train: base moved; rebuild required",
                                 finished_at: created_at + 1.minute, created_at: created_at)
      members.each_with_index { |job, index| MergeTrainMember.create!(merge_train: train, job: job, position: index, state: "failed") }
      train
    end

    it "holds the bundle once a runaway-protected member's approval was spent on a failed bundle" do
      a = approved_job(1)
      b = approved_job(2)
      b.update_columns(runaway_protection: "too_many_failed_workflows", runaway_protection_at: 5.hours.ago, approved_at: 4.hours.ago)
      fail_bundle_for!([ a, b ], created_at: 3.hours.ago)

      expect(described_class.blocker_reason(repository)).to start_with("runaway protection holds #{b.slug}")
      expect(described_class.try_dispatch!(repository)).to be_nil
      expect(StepDispatcher).not_to have_received(:start_workflow)
    end

    it "holds a rebuild too, and lets an operator's later approval buy an attempt" do
      a = approved_job(1)
      b = approved_job(2)
      b.update_columns(runaway_protection: "too_many_failed_workflows", runaway_protection_at: 5.hours.ago, approved_at: 4.hours.ago)
      fail_bundle_for!([ a, b ], created_at: 3.hours.ago)

      expect(described_class.try_dispatch!(repository, bypass_cooldown: true)).to be_nil

      b.update_columns(approved_at: 1.hour.ago, approved_by_user_id: user.id)
      expect(described_class.try_dispatch!(repository, bypass_cooldown: true)).to be_present
    end
  end

  it "defers before creating a train when no landing lane can be allocated" do
    members = [ approved_job(1), approved_job(2) ]
    allow(WorkDefinitions).to receive(:free_landing_lane_for).and_return(nil)

    expect { described_class.try_dispatch!(repository) }.not_to change(MergeTrain, :count)
    expect(members.map { |job| job.reload.state }).to eq(%w[approved approved])
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  it "holds ordinary dispatch after a member exhausts the landing repair ladder" do
    member = approved_job(1)
    approved_job(2)
    2.times do
      workflow = Workflow.create!(job: member, trigger_kind: "merge_train", state: "failed", problem_code: "required_commit_unavailable")
      attach_work_unit(workflow, kind: "job_bundle")
    end

    # The shared trigger does not make a successful Epic train a bundle success.
    Workflow.create!(job: member, trigger_kind: "merge_train", state: "succeeded")
    expect(described_class.blocker_reason(repository)).to include("landing_repair_exhausted")
    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(described_class.blocker_reason(repository, bypass_cooldown: true)).to be_nil
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  it "creates a bundle-backed train, locks members into :landing, and starts the workflow" do
    a = approved_job(1)
    b = approved_job(2)

    expect(described_class.blocker_reason(repository)).to be_nil
    workflow = described_class.try_dispatch!(repository)

    expect(workflow).to be_present
    expect(workflow.trigger_kind).to eq("merge_train")
    expect(workflow.work_unit).to be_present
    expect(workflow.work_unit.kind).to eq("job_bundle")
    expect(workflow.work_unit.scope_type).to eq("repository")
    expect(workflow.work_unit.scope_id).to eq(repository.id)
    expect(workflow.work_unit.member_jobs).to contain_exactly(a, b)
    train = MergeTrain.last
    expect(train.epic_id).to be_nil
    expect(train.priority).to eq("medium")
    expect(train.repository).to eq(repository)
    expect(train.base_branch).to eq(repository.default_branch)
    expect(train.members.count).to eq(2)
    expect(workflow.artifact("merge_train_id")).to eq(train.id)
    # Pinned so the workspace base is the train's target, not a member's
    # stack parent (see MergeTrainDispatcher).
    expect(workflow.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)).to eq(train.base_branch)
    expect(a.reload.state).to eq("landing")
    expect(b.reload.state).to eq("landing")
    expect(StepDispatcher).to have_received(:start_workflow).with(workflow)
  end

  it "defers without waiting under member locks when a deletion claim races the preflight" do
    a = approved_job(1)
    b = approved_job(2)
    preflight_calls = 0
    allow(BranchCleanup::DeletionFence).to receive(:ensure_present!).and_wrap_original do |method, job:|
      method.call(job:).tap do
        preflight_calls += 1
        if preflight_calls == 2
          job.update_columns(branch_deletion_claimed_at: Time.current, branch_deletion_claimed_sha: job.head_sha)
        end
      end
    end

    expect(described_class.try_dispatch!(repository)).to be_nil

    expect(preflight_calls).to eq(2)
    expect(MergeTrain.count).to eq(0)
    expect(a.reload).to be_approved
    expect(b.reload).to be_approved
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  # A main-branch grade starts after every landing and used to inherit the
  # repository lock scope, holding it for the whole grade -- 41 to 253 minutes
  # in production. The launcher then refused the next bundle, try_dispatch!
  # rescued the LockConflict to nil, and the queue sat idle with 98 approved
  # Jobs reporting only `waiting_epicless_bundle`.
  it "dispatches a bundle while a main-branch grade is running" do
    approved_job(1)
    approved_job(2)
    grader_job = Factories.job_record(
      user: user, repository: repository, issue_number: nil,
      kind: "main_grader", state: "running"
    )
    grader_workflow = Workflow.create!(job: grader_job, trigger_kind: "main_grader", state: "running")
    attach_work_unit(grader_workflow, state: "running", kind: "main_grader")

    expect(described_class.blocker_reason(repository)).to be_nil
    expect(described_class.try_dispatch!(repository)).to be_present
  end

  # Regression: every bundle took a repository-wide lock, so with three
  # landing lanes a wedged bundle held every other epicless Job out of the
  # two free lanes for hours.
  it "dispatches a second bundle into a free lane beside an active one" do
    repository.update!(landing_concurrency: 2)
    first_members = [ approved_job(1), approved_job(2) ]
    first = described_class.try_dispatch!(repository)
    expect(first.work_unit.member_jobs).to match_array(first_members)
    expect(first.work_unit.work_unit_locks.pluck(:lock_key)).not_to include("repository:#{repository.id}")

    second_members = [ approved_job(3), approved_job(4) ]
    expect(described_class.blocker_reason(repository)).to be_nil
    second = described_class.try_dispatch!(repository)

    expect(second).to be_present
    expect(second.work_unit.member_jobs).to match_array(second_members)
    expect(second.artifact(WorkDefinitions::LANDING_LANE_ARTIFACT)).not_to eq(first.artifact(WorkDefinitions::LANDING_LANE_ARTIFACT))
  end

  it "keeps bundles serialized on a single landing lane" do
    approved_job(1)
    approved_job(2)
    expect(described_class.try_dispatch!(repository)).to be_present
    approved_job(3)
    approved_job(4)

    expect(described_class.try_dispatch!(repository)).to be_nil
  end

  it "names the work unit holding a lock the bundle needs" do
    approved_job(1)
    approved_job(2)
    other_job = Factories.job_record(
      user: user, repository: repository, issue_number: nil,
      kind: "main_grader", state: "running"
    )
    other_workflow = Workflow.create!(job: other_job, trigger_kind: "main_grader", state: "running")
    unit = attach_work_unit(other_workflow, state: "running", kind: "main_grader")
    unit.work_unit_locks.create!(lock_key: "landing:repository:#{repository.id}")

    expect(described_class.blocker_reason(repository))
      .to eq("main_grader #{other_workflow.slug} holds landing:repository:#{repository.id}; the job bundle starts once it releases")
    expect(described_class.try_dispatch!(repository)).to be_nil
  end

  it "does not dispatch when any member no longer satisfies delivery approval" do
    valid = approved_job(1)
    invalid = approved_job(2)
    allow(LandingApprovalGate).to receive(:satisfied?) { |job, **| job != invalid }

    expect(described_class.try_dispatch!(repository)).to be_nil

    expect(LandingApprovalGate).to have_received(:satisfied?).with(valid, policy: instance_of(DeliveryPolicy))
    expect(LandingApprovalGate).to have_received(:satisfied?).with(invalid, policy: instance_of(DeliveryPolicy))
    expect(MergeTrain.count).to eq(0)
    expect(valid.reload).to be_approved
    expect(invalid.reload).to be_approved
  end

  it "creates the bundle train on the delivery track landing branch shared by the members" do
    a = approved_job(1)
    b = approved_job(2)
    a.update!(delivery_track: "hotfix")
    b.update!(delivery_track: "hotfix")
    policy = instance_double(DeliveryPolicy)
    allow(DeliveryPolicy).to receive(:for).and_return(policy)
    allow(policy).to receive(:approval_configured?).and_return(false)
    allow(policy).to receive(:job_landing_branch).and_return("release")

    workflow = described_class.try_dispatch!(repository)

    expect(workflow).to be_present
    expect(MergeTrain.last.base_branch).to eq("release")
  end

  it "does not create one bundle train for members targeting different landing branches" do
    a = approved_job(1)
    approved_job(2)
    a.update!(delivery_track: "hotfix")
    policy = instance_double(DeliveryPolicy)
    allow(DeliveryPolicy).to receive(:for).and_return(policy)
    allow(policy).to receive(:approval_configured?).and_return(false)
    allow(policy).to receive(:job_landing_branch) do |job|
      job.delivery_track == "hotfix" ? "release" : repository.default_branch
    end

    expect(described_class.blocker_reason(repository))
      .to eq("merge train members target multiple landing branches: #{repository.default_branch}, release")
    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  it "persists dependency order into merge train member positions" do
    AppSetting.current.update!(merge_train_max_size: 2)
    approved_job(1)
    prerequisite = approved_job(2)
    dependent = approved_job(3, parent_job: prerequisite)

    described_class.try_dispatch!(repository)

    positioned_jobs = MergeTrain.last.members.order(:position).map(&:job)
    expect(positioned_jobs).to eq([ prerequisite, dependent ])
  end

  # Lead L16: Lineage.lock_all! takes Jobs ids ascending; locking members in
  # bundle position order could deadlock against it on two shared Jobs.
  it "locks its members in ascending id order, whatever their bundle order" do
    AppSetting.current.update!(merge_train_max_size: 2)
    dependent = approved_job(1)
    prerequisite = approved_job(2)
    dependent.update_columns(parent_job_id: prerequisite.id)
    locked_job_ids = []
    allow(Syrus::LockOrder::Checker).to receive(:observe).and_wrap_original do |original, model_class, connection, ids: []|
      locked_job_ids.concat(ids) if model_class == Job && MergeTrain.none?
      original.call(model_class, connection, ids: ids)
    end

    described_class.try_dispatch!(repository)

    expect(MergeTrain.last.members.order(:position).map(&:job)).to eq([ prerequisite, dependent ])
    member_ids = [ dependent.id, prerequisite.id ]
    expect(locked_job_ids.select { |id| member_ids.include?(id) }.uniq).to eq(member_ids.sort)
  end

  it "does nothing when the feature flag is disabled" do
    Feature.find_by(slug: "epicless_job_bundling").update!(enabled: false)
    approved_job(1)
    approved_job(2)

    expect(described_class.blocker_reason(repository)).to eq("epicless job bundling is disabled")
    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "does nothing when there are fewer than 2 same-tier candidates" do
    approved_job(1)

    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "does not dispatch a manually paused Job as a bundle member" do
    approved_job(1)
    paused = approved_job(2)
    paused.update!(manual_paused: true)

    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(paused.reload.state).to eq("approved")
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  it "does not dispatch a Job with requested-changes attention as a bundle member" do
    approved_job(1)
    held = approved_job(2)
    held.update!(needs_attention_reason: Job::REQUESTED_CHANGES_ATTENTION_REASON)

    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(held.reload.state).to eq("approved")
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  it "rechecks landing holds after locking members" do
    approved_job(1)
    held = approved_job(2)
    assembly_count = 0
    allow(LandingBundleAssembler).to receive(:for_repository).and_wrap_original do |method, *args|
      result = method.call(*args)
      assembly_count += 1
      Job.where(id: held.id).update_all(manual_paused: true) if assembly_count == 2
      result
    end

    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(held.reload).to be_manual_paused
    expect(held.state).to eq("approved")
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  it "does not dispatch while a bundle member owner's landing queue is paused" do
    approved_job(1)
    approved_job(2)
    user.update!(landing_paused: true)

    expect(described_class.blocker_reason(repository)).to eq("landing queue is paused")
    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  it "does nothing when the repository already has a landing in progress" do
    approved_job(1)
    approved_job(2)
    Factories.job_record(user: user, repository: repository, issue_number: 99, state: "landing", pr_number: 999)

    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "does not dispatch a second bundle when the repository already has an active job bundle" do
    approved_job(1)
    approved_job(2)
    active_train = MergeTrain.create!(repository: repository, base_branch: repository.default_branch, priority: "medium", state: "grading")

    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.all).to contain_exactly(active_train)
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  # A failed train is terminal and does not block, so this reason almost always
  # means a *replacement* bundle is already running -- often dispatched seconds
  # after the failure that prompted a rebuild. The bare message read like a
  # deadlock and sent an operator hunting for one; naming the train answers it.
  it "names the train that is actually holding the repository" do
    approved_job(1)
    approved_job(2)
    active_train = MergeTrain.create!(repository: repository, base_branch: repository.default_branch, priority: "medium", state: "grading")

    expect(described_class.blocker_reason(repository))
      .to eq("#{repository.slug} already has an active job bundle (train ##{active_train.id}, grading)")
  end

  it "is not blocked by a failed bundle train" do
    approved_job(1)
    approved_job(2)
    MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium", state: "failed")

    expect(described_class.blocker_reason(repository)).not_to match(/already has an active job bundle/)
  end

  it "is unaffected by an active Epic-backed merge train in the same repository (blocked by the shared landing slot instead)" do
    epic = Factories.epic(user: user, repository: repository)
    epic_child = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 50, state: "landing", pr_number: 950)
    MergeTrain.create!(epic: epic, repository: repository, base_branch: "master", state: "grading")
    approved_job(1)
    approved_job(2)

    expect(described_class.blocker_reason(repository)).to eq("#{epic_child.slug} is already landing for #{repository.slug}")
    expect(described_class.try_dispatch!(repository)).to be_nil
  end

  it "does not dispatch while a landing WorkUnit owns the repository landing slot" do
    owner = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 50,
      state: "implemented",
      pr_number: 950,
      branch_name: "syrus/issue-50"
    )
    workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: owner)
    workflow.work_unit.update!(state: "running")
    approved_job(1)
    approved_job(2)

    expect(described_class.blocker_reason(repository)).to eq("#{owner.slug} is already landing for #{repository.slug}")
    expect(described_class.try_dispatch!(repository)).to be_nil
  end

  it "sees an active bundle holding a non-default track landing lock" do
    owner = approved_job(50)
    owner.update!(delivery_track: "release")
    approved_job(1).update!(delivery_track: "release")
    approved_job(2).update!(delivery_track: "release")
    policy = instance_double(DeliveryPolicy, approval_configured?: false)
    allow(DeliveryPolicy).to receive(:for).and_return(policy)
    allow(policy).to receive(:job_landing_branch).and_return("release")
    workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: owner)
    workflow.work_unit.update!(state: "running", kind: "job_bundle")

    expect(described_class.blocker_reason(repository)).to eq("#{repository.slug} already has an active job bundle")
  end

  it "does not let a landing lock on another delivery track block a bundle" do
    owner = approved_job(50)
    owner.update!(delivery_track: "hotfix")
    approved_job(1).update!(delivery_track: "release")
    approved_job(2).update!(delivery_track: "release")
    policy = instance_double(DeliveryPolicy, approval_configured?: false)
    allow(DeliveryPolicy).to receive(:for).and_return(policy)
    allow(policy).to receive(:job_landing_branch) { |job| job.delivery_track }
    workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: owner)
    workflow.work_unit.update!(state: "running")

    expect(described_class.blocker_reason(repository)).to be_nil
  end

  it "names the holder of a non-default track landing lock" do
    owner = approved_job(50)
    owner.update!(delivery_track: "release")
    approved_job(1).update!(delivery_track: "release")
    approved_job(2).update!(delivery_track: "release")
    policy = instance_double(DeliveryPolicy, approval_configured?: false)
    allow(DeliveryPolicy).to receive(:for).and_return(policy)
    allow(policy).to receive(:job_landing_branch).and_return("release")
    workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: owner)
    workflow.work_unit.update!(state: "running")

    expect(described_class.blocker_reason(repository)).to eq("#{owner.slug} is already landing for #{repository.slug}")
  end

  it "dispatches the remaining members when a non-member's work cannot finish" do
    # A ci_failure repair blocked on `ci_repair_safety` waits for its recorded
    # base SHA to be graded healthy. When that base has been superseded the
    # condition never clears, so the unit sits `blocked` -- which is one of
    # WorkUnits::Ownership::ACTIVE_STATES -- forever.
    #
    # The assembler already drops a Job holding an active unit, so `stuck` is not
    # a bundle member. It must not veto the bundle either: gating on a wider set
    # than the actual members let a single unsatisfiable repair stop every other
    # approved Job in the repository from landing, with the landing queue
    # reporting only `waiting_epicless_bundle` and no failure recorded anywhere.
    stuck = approved_job(1)
    approved_job(2)
    approved_job(3)
    blocked_workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: stuck)
    blocked_workflow.work_unit.update!(state: "blocked", blocked_reason: "ci_repair_safety")

    workflow = described_class.try_dispatch!(repository)

    expect(workflow).to be_present
    expect(MergeTrain.count).to eq(1)
    member_job_ids = MergeTrain.sole.members.map(&:job_id)
    expect(member_job_ids).not_to include(stuck.id)
    expect(member_job_ids.size).to eq(2)
    # The unsatisfiable repair is left exactly as it was -- clearing it is a
    # separate concern from not being held hostage by it.
    expect(stuck.reload.state).to eq("approved")
    expect(blocked_workflow.work_unit.reload.state).to eq("blocked")
  end

  it "does not dispatch while a rebase workflow is active for a bundle member" do
    a = approved_job(1)
    approved_job(2)
    workflow = WorkUnits::Launcher.instantiate(kind: "rebase", job: a)
    workflow.update!(state: "running")
    workflow.work_unit.update!(state: "running")

    expect(described_class.blocker_reason(repository)).to eq("active workflow #{workflow.slug} must finish before the job bundle starts")
    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "does not dispatch while a rebase WorkUnit owns a bundle member before a workflow is linked" do
    a = approved_job(1)
    approved_job(2)
    intent = WorkIntent.create!(
      kind: "rebase",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: a.id,
      actor: user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "rebase",
      state: "running",
      repository: repository,
      scope_type: "job",
      scope_id: a.id
    )
    unit.work_unit_members.create!(job: a, role: "primary")

    expect(described_class.blocker_reason(repository)).to eq("active rebase workflow must finish before the job bundle starts")
    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "does not dispatch while any active WorkUnit owns a bundle member" do
    a = approved_job(1)
    approved_job(2)
    workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: a)
    workflow.work_unit.update!(state: "running")

    expect(described_class.blocker_reason(repository)).to eq("active workflow #{workflow.slug} must finish before the job bundle starts")
    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "cancels obsolete automatic visual diff work before dispatching a bundle" do
    a = approved_job(1)
    b = approved_job(2)
    visual_diff = WorkUnits::Launcher.instantiate(
      kind: "visual_diff",
      job: a,
      artifacts: { "visual_diff_source" => VisualDiffSubmission::AUTOMATIC_SOURCE }
    )
    visual_diff.work_unit.update!(state: "running")
    visual_diff.update!(state: "running")

    workflow = described_class.try_dispatch!(repository)

    expect(visual_diff.reload).to be_cancelled
    expect(visual_diff.work_unit.reload).to be_cancelled
    expect(workflow).to be_present
    expect(workflow.work_unit.member_jobs).to contain_exactly(a, b)
  end

  it "does not dispatch while an active WorkUnit lock owns a bundle member without membership" do
    a = approved_job(1)
    approved_job(2)
    intent = WorkIntent.create!(
      kind: "ci_failure",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: a.id,
      actor: user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "ci_failure",
      state: "running",
      repository: repository,
      scope_type: "job",
      scope_id: a.id
    )
    unit.work_unit_locks.create!(lock_key: "job:#{a.id}")

    expect(described_class.blocker_reason(repository)).to eq("active work unit WU-#{unit.id} must finish before the job bundle starts")
    expect { described_class.try_dispatch!(repository) }.not_to raise_error
    expect(MergeTrain.count).to eq(0)
  end

  it "treats a WorkUnit lock race during dispatch as a no-op instead of raising" do
    approved_job(1)
    approved_job(2)

    allow(WorkUnits::Launcher).to receive(:instantiate).and_raise(
      WorkUnits::Launcher::LockConflict.new(
        lock_key: "job:1",
        work_unit: instance_double(WorkUnit, id: 123, kind: "ci_failure")
      )
    )

    expect { described_class.try_dispatch!(repository) }.not_to raise_error
  end

  # Regression: when the launcher could not identify the lock owner, the
  # conflict carried a PendingWorkUnit placeholder, and the deferral log line
  # called `kind` on it. The NoMethodError escaped the rescue and aborted the
  # whole landing-queue pass, skipping every repository after this one.
  it "defers quietly when the lock owner could not be identified" do
    approved_job(1)
    approved_job(2)

    allow(WorkUnits::Launcher).to receive(:instantiate)
      .and_raise(WorkUnits::Launcher::LockConflict.new(lock_key: "landing:repository:#{repository.id}", work_unit: nil))

    expect { expect(described_class.try_dispatch!(repository)).to be_nil }.not_to raise_error
  end

  it "does not re-dispatch during the cooldown after a failed bundle" do
    approved_job(1)
    approved_job(2)
    MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                       state: "failed", finished_at: 5.minutes.ago)

    expect(described_class.try_dispatch!(repository)).to be_nil
    expect(MergeTrain.where(state: "building").count).to eq(0)
  end

  it "allows explicit rebuilds to bypass the failed-bundle cooldown" do
    approved_job(1)
    approved_job(2)
    MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                       state: "failed", failure_reason: "merge_train failed", finished_at: 5.minutes.ago)

    expect(described_class.try_dispatch!(repository, bypass_cooldown: true)).to be_present
  end

  it "re-dispatches once the cooldown has elapsed" do
    approved_job(1)
    approved_job(2)
    MergeTrain.create!(repository: repository, base_branch: "master", priority: "medium",
                       state: "failed", finished_at: (described_class::RETRY_COOLDOWN + 1.minute).ago)

    expect(described_class.try_dispatch!(repository)).to be_present
  end

  it "re-dispatches immediately after a stale-base bundle failure, same as an Epic-backed train" do
    approved_job(1)
    approved_job(2)
    MergeTrain.create!(
      repository: repository, base_branch: "master", priority: "medium",
      state: "failed",
      failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
      failure_reason: "merge_train: base moved from oldbase to newbase; rebuild required",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(repository)).to be_present
  end

  it "uses the structured failure code, not explanation wording, for bundle cooldown bypasses" do
    approved_job(1)
    approved_job(2)
    MergeTrain.create!(
      repository: repository, base_branch: "master", priority: "medium",
      state: "failed",
      failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
      failure_reason: "integration branch needs a fresh build",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(repository)).to be_present
  end

  it "re-dispatches immediately after an old bundle missing base tracking fails" do
    approved_job(1)
    approved_job(2)
    MergeTrain.create!(
      repository: repository, base_branch: "master", priority: "medium",
      state: "failed",
      failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
      failure_reason: "merge_train: missing built base SHA; rebuild required",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(repository)).to be_present
  end

  it "re-dispatches immediately after a stale bundle member-state failure" do
    approved_job(1)
    approved_job(2)
    MergeTrain.create!(
      repository: repository, base_branch: "master", priority: "medium",
      state: "failed",
      failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
      failure_reason: "merge_train: members not in :landing (5457, 5467); rebuild required",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(repository)).to be_present
  end

  it "re-dispatches immediately after a transient landing-start blocker failure" do
    approved_job(1)
    approved_job(2)
    MergeTrain.create!(
      repository: repository, base_branch: "master", priority: "medium",
      state: "failed",
      failure_code: LandingFailureCode::LANDING_START_BLOCKED,
      failure_reason: "landing start blocked: dependency failed",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(repository)).to be_present
  end

  # Regression: looking for a failed bundle whose repair could be replayed ran
  # the expensive eligibility check against every failed bundle the repository
  # ever had, before comparing members. On production that was minutes of
  # queries inside the dispatch transaction, holding every member's row lock
  # while concurrent approvals timed out waiting for it.
  describe "fix replay source lookup" do
    def failed_bundle!(members, finished_at:)
      train = MergeTrain.create!(repository: repository, base_branch: repository.default_branch, priority: "medium",
                                 state: "failed", integration_branch: "syrus/train-#{SecureRandom.hex(3)}",
                                 integration_sha: SecureRandom.hex(20), finished_at: finished_at)
      members.each_with_index { |job, index| MergeTrainMember.create!(merge_train: train, job: job, position: index, state: "failed") }
      train
    end

    it "checks eligibility only for failed bundles with exactly the same members, in order" do
      a, b, c = approved_job(1), approved_job(2), approved_job(3)
      5.times { |index| failed_bundle!([ a, c ], finished_at: (index + 1).minutes.ago) }
      failed_bundle!([ a, b, c ], finished_at: 1.minute.ago)
      reordered = failed_bundle!([ b, a ], finished_at: 2.minutes.ago)
      match = failed_bundle!([ a, b ], finished_at: 3.minutes.ago)
      checked = []
      allow(MergeTrainFixReplay).to receive(:eligible_source?).and_wrap_original do |original, train|
        checked << train.id if train
        original.call(train)
      end
      allow(MergeTrainFixReplay).to receive(:source_artifacts_for).and_call_original

      described_class.new(repository).send(:fix_replay_artifacts_for, [ a, b ])

      expect(checked.uniq).to eq([ match.id ])
      expect(checked).not_to include(reordered.id)
    end

    it "replays the most recent eligible matching bundle" do
      a, b = approved_job(1), approved_job(2)
      older = failed_bundle!([ a, b ], finished_at: 10.minutes.ago)
      newer = failed_bundle!([ a, b ], finished_at: 2.minutes.ago)
      allow(MergeTrainFixReplay).to receive(:eligible_source?) { |train| train.id == older.id }
      allow(MergeTrainFixReplay).to receive(:source_artifacts_for).and_return({ "replay" => true })

      described_class.new(repository).send(:fix_replay_artifacts_for, [ a, b ])

      expect(MergeTrainFixReplay).to have_received(:eligible_source?).with(newer).ordered
      expect(MergeTrainFixReplay).to have_received(:source_artifacts_for).with(older)
    end
  end

  # Regression: a lock conflict while instantiating the bundle workflow was
  # rescued after escaping a plain nested transaction block. Inside a caller's
  # transaction nothing rolled back, so the caller committed a building train
  # and landing members with no workflow, and that train then blocked every
  # later bundle for the repository.
  it "leaves no train behind when instantiating the workflow conflicts inside a caller's transaction" do
    a, b = approved_job(1), approved_job(2)
    allow(LandingBundleAssembler).to receive(:for_repository).and_return(
      LandingBundleAssembler::Result.new(ready: true, reason: nil, priority: "medium", members: [ a, b ])
    )
    allow(WorkUnits::Launcher).to receive(:instantiate)
      .and_raise(WorkUnits::Launcher::LockConflict.new(lock_key: "landing:repository:#{repository.id}", work_unit: nil))

    result = :unset
    expect {
      ActiveRecord::Base.transaction { result = described_class.try_dispatch!(repository) }
    }.not_to change(MergeTrain, :count)

    expect(WorkUnits::Launcher).to have_received(:instantiate)
    expect(result).to be_nil
    expect([ a.reload.state, b.reload.state ]).to eq(%w[approved approved])
    expect(MergeTrainMember.where(job_id: [ a.id, b.id ])).to be_empty
  end
end
