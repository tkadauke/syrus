require "rails_helper"

RSpec.describe MergeTrainDispatcher do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }
  let_it_be(:epic) { Factories.epic(user: user, repository: repository) }

  def configure_release_track(name)
    clone = RepositoryBareClone.new(repository)
    allow(RepositoryBareClone).to receive(:new).and_call_original
    allow(RepositoryBareClone).to receive(:new).with(repository).and_return(clone)
    allow(clone).to receive(:read_from_default_branch).and_call_original
    allow(clone).to receive(:read_from_default_branch).with(SyrusYml::CONFIG_FILE).and_return(<<~YAML)
      delivery:
        tracks:
          default:
            branch: #{repository.default_branch}
          #{name}:
            branch: release
    YAML
  end

  def approved_child(issue_number)
    Factories.job_record(
      user: user, repository: repository, epic: epic,
      issue_number: issue_number, state: "approved",
      pr_number: 500 + issue_number, branch_name: "syrus/issue-#{issue_number}"
    )
  end

  before do
    epic.update_columns(state: "in_progress")
    epic.reload
  end

  it "defers before creating a train when no landing lane can be allocated" do
    members = [ approved_child(1), approved_child(2) ]
    allow(WorkDefinitions).to receive(:free_landing_lane_for).and_return(nil)

    expect { described_class.try_dispatch!(epic) }.not_to change(MergeTrain, :count)
    expect(members.map { |job| job.reload.state }).to eq(%w[approved approved])
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "holds ordinary dispatch after a member exhausts the landing repair ladder" do
    member = approved_child(1)
    approved_child(2)
    2.times do
      Workflow.create!(job: member, trigger_kind: "merge_train", state: "failed", problem_code: "required_commit_unavailable")
    end

    expect(described_class.blocker_reason(epic)).to include("landing_repair_exhausted")
    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(described_class.blocker_reason(epic, bypass_cooldown: true)).to be_nil
    expect(MergeTrain.where(epic: epic)).to be_empty
    expect(Workflow.where(job: member, trigger_kind: "merge_train", state: "queued")).to be_empty
  end

  it "creates a train, locks members into :landing, and starts the workflow" do
    a = approved_child(1)
    b = approved_child(2)

    expect(described_class.blocker_reason(epic)).to be_nil
    workflow = described_class.try_dispatch!(epic)

    expect(workflow).to be_present
    expect(workflow.trigger_kind).to eq("merge_train")
    train = MergeTrain.last
    expect(train.epic).to eq(epic)
    expect(train.base_branch).to eq(repository.default_branch)
    expect(train.members.map(&:job)).to contain_exactly(a, b)
    expect(workflow.artifact("merge_train_id")).to eq(train.id)
    expect(a.reload.state).to eq("landing")
    expect(b.reload.state).to eq("landing")
    expect(workflow.first_step.runs.sole).to be_queued
  end

  it "defers without waiting under member locks when a deletion claim races the preflight" do
    a = approved_child(1)
    b = approved_child(2)
    preflighted = Set.new
    allow(BranchCleanup::DeletionFence).to receive(:ensure_present!).and_wrap_original do |method, job:, **options|
      method.call(job: job, **options).tap do
        if preflighted.add?(job.id) && preflighted.superset?([ a.id, b.id ].to_set)
          job.update_columns(branch_deletion_claimed_at: Time.current, branch_deletion_claimed_sha: job.head_sha)
        end
      end
    end

    expect(described_class.try_dispatch!(epic)).to be_nil

    expect([ a.reload, b.reload ]).to include(have_attributes(branch_deletion_claimed_at: be_present))
    expect(MergeTrain.count).to eq(0)
    expect(a.reload).to be_approved
    expect(b.reload).to be_approved
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  # Regression: the train workflow carried no base branch, so its workspace
  # base fell back to the anchor Job's open stack parent. landing_fix then
  # diffed the whole integration branch against that member branch -- 10
  # minutes until GitRunner killed it -- and failed the train after hours of
  # grading.
  it "pins the train's base branch on the workflow even when the anchor Job is stacked" do
    parent = approved_child(3)
    child = approved_child(4)
    child.update!(parent_job: parent)

    workflow = described_class.try_dispatch!(epic)

    expect(workflow.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)).to eq(MergeTrain.last.base_branch)
    expect(WorkflowWorkspace.base_ref_for(workflow.job, workflow: workflow)).to eq("origin/#{repository.default_branch}")
  end

  it "does not dispatch when any member no longer satisfies delivery approval" do
    valid = approved_child(1)
    invalid = approved_child(2)
    allow(LandingApprovalGate).to receive(:satisfied?) { |job, **| job != invalid }

    expect(described_class.try_dispatch!(epic)).to be_nil

    expect(MergeTrain.count).to eq(0)
    expect(valid.reload).to be_approved
    expect(invalid.reload).to be_approved
  end

  it "rechecks requested-changes attention after locking members" do
    approved_child(1)
    held = approved_child(2)
    # Introduce the hold after eligibility was checked, before member locks.
    allow(BranchCleanup::DeletionFence).to receive(:ensure_present!).and_wrap_original do |method, job:, **options|
      method.call(job: job, **options).tap do
        if job == held
          Job.where(id: held.id).update_all(needs_attention_reason: Job::REQUESTED_CHANGES_ATTENTION_REASON)
        end
      end
    end

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(held.reload.needs_attention_reason).to eq(Job::REQUESTED_CHANGES_ATTENTION_REASON)
    expect(held.state).to eq("approved")
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "creates the train on the delivery track landing branch shared by the members" do
    a = approved_child(1)
    b = approved_child(2)
    a.update!(delivery_track: "hotfix")
    b.update!(delivery_track: "hotfix")
    configure_release_track("hotfix")

    workflow = described_class.try_dispatch!(epic)

    expect(workflow).to be_present
    expect(MergeTrain.last.base_branch).to eq("release")
  end

  it "does not create one train for members targeting different landing branches" do
    a = approved_child(1)
    b = approved_child(2)
    a.update!(delivery_track: "hotfix")
    configure_release_track("hotfix")

    expect(described_class.blocker_reason(epic))
      .to eq("merge train members target multiple landing branches: #{repository.default_branch}, release")
    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "carries a keep_fixes source artifact from a failed stale-base train with the same members" do
    AppSetting.current.update!(merge_train_failure_policy: "keep_fixes")
    a = approved_child(1)
    b = approved_child(2)
    failed_train = MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "master",
      integration_branch: "syrus/merge-train-old",
      integration_sha: "oldint999",
      state: "failed",
      failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
      failure_reason: "merge_train: base moved from oldbase123 to newbase456; rebuild required",
      finished_at: Time.current
    )
    [ a, b ].each_with_index { |job, i| MergeTrainMember.create!(merge_train: failed_train, job: job, position: i, state: "failed") }
    Workflow.create!(
      job: b,
      trigger_kind: "merge_train",
      state: "failed",
      artifacts: {
        "merge_train_id" => failed_train.id,
        "merge_train_base_sha" => "oldbase123",
        "merge_train_stale_base" => { "reason" => "base_moved" }
      },
      failure_reason: failed_train.failure_reason
    )

    workflow = described_class.try_dispatch!(epic)

    expect(workflow.artifact(MergeTrainFixReplay::SOURCE_TRAIN_ARTIFACT)).to eq(failed_train.id)
  end

  it "does not carry a keep_fixes source artifact when the failed train's members changed" do
    AppSetting.current.update!(merge_train_failure_policy: "keep_fixes")
    a = approved_child(1)
    b = approved_child(2)
    failed_train = MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "master",
      integration_branch: "syrus/merge-train-old",
      integration_sha: "oldint999",
      state: "failed",
      failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
      failure_reason: "merge_train: base moved from oldbase123 to newbase456; rebuild required",
      finished_at: Time.current
    )
    MergeTrainMember.create!(merge_train: failed_train, job: a, position: 0, state: "failed")
    Workflow.create!(
      job: a,
      trigger_kind: "merge_train",
      state: "failed",
      artifacts: {
        "merge_train_id" => failed_train.id,
        "merge_train_base_sha" => "oldbase123",
        "merge_train_stale_base" => { "reason" => "base_moved" }
      },
      failure_reason: failed_train.failure_reason
    )

    workflow = described_class.try_dispatch!(epic)

    expect(workflow.artifact(MergeTrainFixReplay::SOURCE_TRAIN_ARTIFACT)).to be_nil
    expect(workflow.work_unit.member_jobs).to contain_exactly(a, b)
  end

  it "starts a linear Epic stack without creating a standalone reconciliation Job" do
    root = approved_child(1)
    leaf = approved_child(2)
    leaf.update!(parent_job: root)
    workflow = nil

    expect {
      workflow = described_class.try_dispatch!(epic)
    }.not_to change(Job, :count)

    train = MergeTrain.last
    expect(train.member_jobs).to eq([ root, leaf ])
    expect(epic.jobs.where("issue_title LIKE ?", "Reconciliation:%")).to be_empty
    expect(workflow.steps.order(:position).pluck(:kind)).to include("merge_train_reconcile")
    expect(workflow.first_step.runs.count).to eq(1)
    expect(workflow.artifact("start_blocked_reason")).to be_nil
  end

  it "starts a nonlinear fan-in train with every leaf and no reconciliation fan-in Job" do
    root = approved_child(1)
    leaf_a = approved_child(2)
    leaf_b = approved_child(3)
    leaf_a.update!(parent_job: root)
    leaf_b.update!(parent_job: root)
    workflow = nil

    expect {
      workflow = described_class.try_dispatch!(epic)
    }.not_to change(Job, :count)

    train = MergeTrain.last
    expect(train.member_jobs).to eq([ root, leaf_a, leaf_b ])
    expect(JobDependency.where(job_id: epic.jobs.select(:id))).to be_empty
    expect(workflow.first_step.runs.count).to eq(1)
    required = %w[merge_train_assemble merge_train_build prepare merge_train_reconcile grader_fanout grader_collect merge_train_land]
    expect(workflow.steps.order(:position).pluck(:kind).select { |kind| required.include?(kind) }).to eq(required)
  end

  it "does not dispatch while the Epic owner's landing queue is paused" do
    approved_child(1)
    user.update!(landing_paused: true)

    expect(described_class.blocker_reason(epic)).to eq("landing queue is paused")
    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "does nothing when the Epic has not released its children for execution" do
    epic.update_columns(state: "backlog")
    epic.reload
    approved_child(1)

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(described_class.blocker_reason(epic)).to eq("waiting for Epic to release")
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "refuses landing while an early-execution upstream Epic is unfinished" do
    allow(Feature).to receive(:early_epic_dependency_execution_enabled?).and_return(true)
    upstream = Factories.epic(user: user, repository: repository, state: "in_progress", title: "Upstream")
    upstream_job = Factories.job_record(
      user: user, repository: repository, epic: upstream, issue_number: 90,
      state: "implemented", pr_number: 590, branch_name: "syrus/upstream"
    )
    upstream_job.runs.create!(trigger_kind: "initial", agent_provider: upstream_job.agent_provider, head_sha: "a" * 40)
    approved_child(1)
    EpicDependency.create!(epic: epic, depends_on_epic: upstream, derived: false)

    expect(epic.reload).to be_releases_jobs_for_execution
    expect(epic).not_to be_landing_dependencies_satisfied
    expect(described_class.blocker_reason(epic)).to eq("waiting for upstream Epic dependencies to complete")
    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "rechecks strict Epic dependencies while holding the dispatch lock" do
    approved_child(1)
    dispatcher = described_class.new(epic)
    allow(dispatcher).to receive(:blocker_reason).and_return(nil)
    allow(epic).to receive(:landing_dependencies_satisfied?).and_return(false)

    expect(dispatcher.try_dispatch!).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(epic.jobs.reload.pluck(:state)).to all(eq("approved"))
  end

  it "does nothing when the Epic is not ready (a child is unapproved)" do
    approved_child(1)
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 2,
                         state: "implemented", pr_number: 502, branch_name: "syrus/issue-2")

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "does not dispatch while a member's PR checks are failing" do
    first = approved_child(1)
    approved_child(2)
    first.update_columns(pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current)

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(first.reload).to be_approved
  end

  it "does nothing when the repository already has a landing in progress" do
    approved_child(1)
    Factories.job_record(user: user, repository: repository, issue_number: 99, state: "landing", pr_number: 999)

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "does nothing when another active work unit owns the repository landing lock" do
    approved_child(1)
    landing_owner = Factories.job_record(user: user, repository: repository, issue_number: 99, state: "approved", pr_number: 999)
    workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: landing_owner)
    workflow.work_unit.update!(state: "running")

    expect(described_class.blocker_reason(epic)).to eq("#{landing_owner.slug} is already landing for #{repository.slug}")
    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
  end

  it "uses the members' non-default track when checking the landing lock" do
    child = approved_child(1)
    child.update!(delivery_track: "release")
    landing_owner = Factories.job_record(
      user: user, repository: repository, issue_number: 99, state: "approved",
      pr_number: 999, delivery_track: "release"
    )
    configure_release_track("release")
    workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: landing_owner)
    workflow.work_unit.update!(state: "running")

    expect(described_class.blocker_reason(epic)).to eq("#{landing_owner.slug} is already landing for #{repository.slug}")
  end

  it "rechecks WorkUnit landing locks inside the dispatch transaction" do
    approved_child(1)
    landing_owner = Factories.job_record(user: user, repository: repository, issue_number: 99, state: "implemented", pr_number: 999)
    workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: landing_owner)
    workflow.work_unit.update!(state: "running")
    dispatcher = described_class.new(epic)
    allow(dispatcher).to receive(:blocker_reason).and_return(nil)

    expect(dispatcher.try_dispatch!).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(epic.jobs.reload.pluck(:state)).to all(eq("approved"))
  end

  it "does not dispatch a second train when the Epic already has an active train" do
    approved_child(1)
    active_train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master", state: "grading")

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.all).to contain_exactly(active_train)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "does not dispatch a second train when the Epic already has an active merge-train workflow" do
    child = approved_child(1)
    attach_work_unit(Workflow.create!(job: child, trigger_kind: "merge_train", state: "running"))

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "ignores legacy merge-train workflows as active train blockers" do
    child = approved_child(1)
    Workflow.create!(job: child, trigger_kind: "merge_train", state: "running")

    expect(described_class.blocker_reason(epic)).to be_nil
  end

  it "does not dispatch when an active merge-train work unit owns the Epic" do
    first = approved_child(1)
    second = approved_child(2)
    other_epic_job = Factories.job_record(user: user, repository: repository, issue_number: 99, state: "queued")
    workflow = Workflow.create!(job: other_epic_job, trigger_kind: "merge_train", state: "running")
    intent = WorkIntent.create!(
      kind: "merge_train",
      state: "requested",
      repository: repository,
      scope_type: "epic",
      scope_id: epic.id,
      actor: user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "merge_train",
      state: "running",
      repository: repository,
      scope_type: "epic",
      scope_id: epic.id,
      workflow: workflow
    )
    [ first, second ].each_with_index do |job, index|
      unit.work_unit_members.create!(job: job, role: index.zero? ? "primary" : "member")
    end

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "does not dispatch the real train while speculative train validation is active" do
    child = approved_child(1)
    attach_work_unit(Workflow.create!(job: child, trigger_kind: "merge_train_validation", state: "running"))

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "does not dispatch while a rebase workflow is active for a train member" do
    child = approved_child(1)
    workflow = Workflow.create!(job: child, trigger_kind: "stack_rebase", state: "running")
    Step.create!(workflow: workflow, kind: "stack_agent_rebase", position: 0)
    attach_work_unit(workflow)

    expect(described_class.blocker_reason(epic)).to eq("active rebase workflow #{workflow.slug} must finish before the merge train starts")
    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  # Regression: a paused rebase for the stack blocked the train as an
  # "active rebase workflow must finish", which it never does on its own. It
  # still blocks (resumed, it would force-push under the integration build),
  # but the reason says it is paused and needs an operator.
  it "names a paused rebase as needing an operator and still does not dispatch" do
    child = approved_child(1)
    workflow = Workflow.create!(job: child, trigger_kind: "stack_rebase", state: "running")
    Step.create!(workflow: workflow, kind: "stack_agent_rebase", position: 0)
    attach_work_unit(workflow, state: "blocked", blocked_reason: WorkUnits::Gates::ManualPause::REASON)

    reason = described_class.blocker_reason(epic)
    expect(reason).to start_with("paused rebase workflow #{workflow.slug} (#{child.slug}) is paused and needs an operator")
    expect(reason).to include("before the merge train starts")
    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "keeps the must-finish reason for a rebase blocked on something that clears by itself" do
    child = approved_child(1)
    workflow = Workflow.create!(job: child, trigger_kind: "stack_rebase", state: "running")
    Step.create!(workflow: workflow, kind: "stack_agent_rebase", position: 0)
    attach_work_unit(workflow, state: "blocked", blocked_reason: "provider_availability")

    expect(described_class.blocker_reason(epic)).to eq("active rebase workflow #{workflow.slug} must finish before the merge train starts")
  end

  describe "runaway protection" do
    def fail_train_for!(members, created_at:)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: repository.default_branch,
                                 state: "failed", failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
 failure_reason: "merge_train: base moved; rebuild required",
                                 finished_at: created_at + 1.minute, created_at: created_at)
      members.each_with_index { |job, index| MergeTrainMember.create!(merge_train: train, job: job, position: index, state: "failed") }
      train
    end

    # Regression: train dispatch launched through WorkUnits::Launcher.instantiate
    # without consulting runaway protection, and a failed train defers its
    # members back to :approved on paths LandingFailureHandler's runaway check
    # never sees, so a runaway-protected member was relaunched indefinitely.
    it "holds the train once a runaway-protected member's approval was spent on a failed train" do
      a = approved_child(1)
      b = approved_child(2)
      b.update_columns(runaway_protection: "too_many_failed_workflows", runaway_protection_at: 2.hours.ago,
                       approved_at: 1.hour.ago, approved_by_user_id: user.id)
      train = fail_train_for!([ a, b ], created_at: 50.minutes.ago)

      reason = described_class.blocker_reason(epic, bypass_cooldown: false)
      expect(reason).to start_with("runaway protection holds #{b.slug} (too_many_failed_workflows): merge train ##{train.id} already failed")
      expect(described_class.try_dispatch!(epic)).to be_nil
      expect(MergeTrain.count).to eq(1)
      expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
    end

    it "spends the approval on the first train, even past the failure cooldown" do
      a = approved_child(1)
      b = approved_child(2)
      b.update_columns(runaway_protection: "too_many_failed_workflows", runaway_protection_at: 5.hours.ago,
                       approved_at: 4.hours.ago, approved_by_user_id: user.id)
      fail_train_for!([ a, b ], created_at: 3.hours.ago)

      expect(described_class.blocker_reason(epic)).to start_with("runaway protection holds #{b.slug}")
    end

    it "lets an operator's approval of a runaway-protected member buy one train attempt" do
      a = approved_child(1)
      b = approved_child(2)
      b.update_columns(runaway_protection: "too_many_failed_workflows", runaway_protection_at: 5.hours.ago,
                       approved_at: 1.hour.ago, approved_by_user_id: user.id)
      fail_train_for!([ a, b ], created_at: 3.hours.ago)

      expect(described_class.blocker_reason(epic)).to be_nil
      expect(described_class.try_dispatch!(epic)).to be_present
    end

    it "does not let an approval nobody made buy another attempt" do
      a = approved_child(1)
      b = approved_child(2)
      b.update_columns(runaway_protection: "too_many_failed_workflows", runaway_protection_at: 5.hours.ago,
                       approved_at: 1.hour.ago, approved_by_user_id: nil)
      fail_train_for!([ a, b ], created_at: 3.hours.ago)

      expect(described_class.blocker_reason(epic)).to start_with("runaway protection holds #{b.slug}")
    end

    it "holds the reconciler's rebuild too" do
      a = approved_child(1)
      b = approved_child(2)
      b.update_columns(runaway_protection: "too_many_failed_workflows", runaway_protection_at: 2.hours.ago,
                       approved_at: 1.hour.ago, approved_by_user_id: user.id)
      fail_train_for!([ a, b ], created_at: 50.minutes.ago)

      expect(described_class.blocker_reason(epic, bypass_cooldown: true)).to start_with("runaway protection holds #{b.slug}")
      expect(described_class.try_dispatch!(epic, bypass_cooldown: true)).to be_nil
      expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
    end

    it "does not hold a member without runaway protection" do
      a = approved_child(1)
      b = approved_child(2)
      b.update_columns(approved_at: 1.hour.ago)
      fail_train_for!([ a, b ], created_at: 50.minutes.ago)

      expect(described_class.blocker_reason(epic).to_s).not_to include("runaway protection")
    end
  end

  it "does not dispatch while a rebase WorkUnit owns a train member before a workflow is linked" do
    child = approved_child(1)
    intent = WorkIntent.create!(
      kind: "stack_rebase",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: child.id,
      actor: user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "stack_rebase",
      state: "running",
      repository: repository,
      scope_type: "job",
      scope_id: child.id
    )
    unit.work_unit_members.create!(job: child, role: "primary")

    expect(described_class.blocker_reason(epic)).to eq("active rebase workflow must finish before the merge train starts")
    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "does not create a train when an approved Epic stack has unresolved external blockers" do
    blocker = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 9,
      state: "implemented",
      pr_number: 509,
      branch_name: "syrus/issue-9"
    )
    child = approved_child(1)
    JobDependency.create!(job: child, depends_on_job: blocker, source: "manual")

    expect(described_class.blocker_reason(epic)).to eq("stack dependencies not ready: #{blocker.slug}")
    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.count).to eq(0)
    expect(Run.where(job: epic.jobs, trigger_kind: "merge_train")).to be_empty
  end

  it "does not re-dispatch during the cooldown after a failed train" do
    approved_child(1)
    MergeTrain.create!(epic: epic, repository: repository, base_branch: "master",
                       state: "failed", finished_at: 5.minutes.ago)

    expect(described_class.try_dispatch!(epic)).to be_nil
    expect(MergeTrain.where(state: "building").count).to eq(0)
  end

  it "allows explicit rebuilds to bypass the failed-train cooldown" do
    approved_child(1)
    MergeTrain.create!(epic: epic, repository: repository, base_branch: "master",
                       state: "failed", failure_reason: "merge_train failed", finished_at: 5.minutes.ago)

    expect(described_class.try_dispatch!(epic, bypass_cooldown: true)).to be_present
  end

  it "re-dispatches immediately after a stale-base train failure" do
    approved_child(1)
    MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "master",
      state: "failed",
      failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
      failure_reason: "merge_train: base moved from oldbase to newbase; rebuild required",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(epic)).to be_present
  end

  it "uses the structured failure code, not explanation wording, for stale-base cooldown bypasses" do
    approved_child(1)
    MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "master",
      state: "failed",
      failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
      failure_reason: "integration branch needs a fresh build",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(epic)).to be_present
  end

  it "re-dispatches immediately after an old train missing base tracking fails" do
    approved_child(1)
    MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "master",
      state: "failed",
      failure_code: LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED,
      failure_reason: "merge_train: missing built base SHA; rebuild required",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(epic)).to be_present
  end

  it "re-dispatches immediately after a transient landing-start blocker failure" do
    approved_child(1)
    MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "master",
      state: "failed",
      failure_code: LandingFailureCode::LANDING_START_BLOCKED,
      failure_reason: "landing start blocked: dependency failed",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(epic)).to be_present
  end

  it "does not bypass the cooldown from stale-base wording when no failure code is stored" do
    approved_child(1)
    MergeTrain.create!(
      epic: epic, repository: repository, base_branch: "master", state: "failed",
      failure_reason: "merge_train: base moved from oldbase to newbase; rebuild required",
      finished_at: 5.minutes.ago
    )

    expect(described_class.try_dispatch!(epic)).to be_nil
  end

  it "re-dispatches once the cooldown has elapsed" do
    approved_child(1)
    MergeTrain.create!(epic: epic, repository: repository, base_branch: "master",
                       state: "failed", finished_at: (described_class::RETRY_COOLDOWN + 1.minute).ago)

    expect(described_class.try_dispatch!(epic)).to be_present
  end
end
