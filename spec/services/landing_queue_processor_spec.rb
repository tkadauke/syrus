require "rails_helper"
require "tmpdir"
require "fileutils"

RSpec.describe LandingQueueProcessor, :ci_only do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  # New repositories no longer opt in to main-branch monitoring, repair, or work blocking,
  # so this spec enables them explicitly.
  let_it_be(:repository) do
    Factories.repository(
      user: user,
      auto_merge_enabled: true,
      main_branch_health_enabled: true,
      main_branch_repair_enabled: true,
      main_branch_repair_blocks_work: true
    )
  end

  def queue_job(issue_number:, approved_at:, parent_job: nil, pr_number: issue_number, repository: self.repository, epic: nil)
    # Start in :implemented so approve! works directly; mirrors the
    # production flow where mark_implemented! happens before approval
    # (post audit, :open → :implemented → :approved is the only
    # legal pre-approval chain).
    Factories.job_record(
      user: user,
      repository: repository,
      issue_number: issue_number,
      pr_number: pr_number,
      parent_job: parent_job,
      epic: epic,
      state: "implemented"
    ).tap do |job|
      job.approve!(via: "github_review")
      job.update!(
        approved_at: approved_at,
        github_mergeable_state: "clean",
        mergeability_checked_at: Time.current
      )
    end
  end

  def active_work_unit_for(job, kind:, state: "running", workflow: nil)
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: kind,
      state: state,
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow
    )
    unit.work_unit_members.create!(job: job, role: "primary")
    unit
  end

  it "lands an approved stack parent before its child" do
    child = queue_job(issue_number: 2, approved_at: 2.minutes.ago)
    parent = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    child.update!(parent_job: parent)

    workflow = described_class.call

    expect(workflow.job).to eq(parent)
    expect(parent.reload).to be_landing
    expect(child.reload).to be_approved
  end

  it "reports the Epic merge-train wait for every approved member of a linear Epic" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    first = queue_job(issue_number: 1, approved_at: 3.minutes.ago, epic: epic)
    second = queue_job(issue_number: 2, approved_at: 2.minutes.ago, parent_job: first, epic: epic)
    third = queue_job(issue_number: 3, approved_at: 1.minute.ago, parent_job: second, epic: epic)

    entries = described_class.entries(Job.where(id: [ first.id, second.id, third.id ]))

    expect(entries.map(&:blocked_reason)).to all(eq({ key: "waiting_epic_merge_train" }))
  end

  it "keeps an outside-Epic stack parent as an individual merge blocker" do
    parent = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    child = queue_job(issue_number: 2, approved_at: 1.minute.ago, parent_job: parent, epic: epic)

    entry = described_class.entries(Job.where(id: child.id)).first

    expect(entry.blocked_reason).to eq({ key: "waiting_to_merge", params: { slug: parent.slug } })
  end

  it "keeps a same-Epic child blocked while its stack parent is not approved for the train" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    parent = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 1,
      pr_number: 1,
      state: "implemented"
    )
    child = queue_job(issue_number: 2, approved_at: 1.minute.ago, parent_job: parent, epic: epic)

    entry = described_class.entries(Job.where(id: child.id)).first

    expect(entry.blocked_reason).to eq({ key: "waiting_epic_siblings" })
    expect(entry.waiting_for_jobs).to contain_exactly(parent)
  end

  it "treats a landing same-Epic stack parent as ready for the active train" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    parent = queue_job(issue_number: 1, approved_at: 2.minutes.ago, epic: epic)
    parent.start_landing!
    parent.save!
    child = queue_job(issue_number: 2, approved_at: 1.minute.ago, parent_job: parent, epic: epic)

    entry = described_class.entries(Job.where(id: child.id)).first

    expect(entry.blocked_reason).to eq({ key: "waiting_epic_merge_train" })
  end

  it "does not re-launch a landing held for a capable worker until one is live" do
    held = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    held.update!(landing_failure_code: LandingFailureCode::NO_CAPABLE_WORKER, landing_failure_reason: "#{LandingFailureCode::NO_CAPABLE_WORKER}: no live worker can run prepare")
    Workflow.create!(
      job: held,
      trigger_kind: "auto_merge",
      state: "failed",
      failure_reason: "#{LandingFailureCode::NO_CAPABLE_WORKER}: no live worker can run prepare",
      artifacts: { LandingCapabilityHold::ARTIFACT => { "queue" => "merges-macos-arm64", "requirements" => { "os" => [ "macos" ] } } }
    )

    workflow = described_class.call

    expect(workflow.job).to eq(ready)
    expect(held.reload).to be_approved
    entry = described_class.entries(Job.where(id: held.id)).first
    expect(entry.blocked_reason).to eq({ key: "waiting_for_capable_worker" })
  end

  it "skips a landing-start blocker while its retry backoff is active" do
    blocked = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    retry_at = 10.minutes.from_now
    blocked.update!(landing_failure_code: LandingFailureCode::LANDING_START_BLOCKED, landing_failure_reason: "landing start blocked: workflow admission budget")
    Workflow.create!(
      job: blocked,
      trigger_kind: "auto_merge",
      state: "failed",
      failure_reason: "landing start blocked: workflow admission budget",
      artifacts: {
        "start_blocked_reason" => "landing start blocked: workflow admission budget",
        "start_blocked_next_check_at" => retry_at.iso8601
      }
    )

    workflow = described_class.call

    expect(workflow.job).to eq(ready)
    expect(blocked.reload).to be_approved
    expect(ready.reload).to be_landing
    entry = described_class.entries(Job.where(id: blocked.id)).first
    expect(entry.blocked_reason).to eq(
      { key: "landing_start_blocked_retrying", params: { retry_at: retry_at.iso8601 } }
    )
  end

  # Regression: a transient landing failure (a prepare that failed on a worker
  # missing a native library) relaunched the landing on every queue pass, 46
  # full prepares in eight hours for one production Job.
  describe "backing off repeated transient landing failures" do
    def fail_landing!(job, finished_at:)
      Workflow.create!(
        job: job,
        trigger_kind: "auto_merge",
        state: "failed",
        finished_at: finished_at,
        failure_reason: "prepare command failed (exit 5): bundle install"
      )
    end

    let!(:flaky) { queue_job(issue_number: 1, approved_at: 2.hours.ago) }
    let!(:ready) { queue_job(issue_number: 2, approved_at: 1.minute.ago) }

    before do
      flaky.update!(
        landing_failure_reason: "prepare command failed (exit 5): bundle install",
        landing_failure_code: LandingFailureCode::TRANSIENT_BLOCKER
      )
    end

    it "relaunches at once after the first transient failures" do
      fail_landing!(flaky, finished_at: 3.minutes.ago)
      fail_landing!(flaky, finished_at: 1.minute.ago)

      workflow = described_class.call

      expect(workflow.job).to eq(flaky)
    end

    it "holds the Job, still approved, once the same kind of failure keeps recurring" do
      fail_landing!(flaky, finished_at: 40.minutes.ago)
      fail_landing!(flaky, finished_at: 20.minutes.ago)
      last = 2.minutes.ago
      fail_landing!(flaky, finished_at: last)

      workflow = described_class.call

      expect(workflow.job).to eq(ready)
      expect(flaky.reload).to be_approved
      entry = described_class.entries(Job.where(id: flaky.id)).first
      expect(entry.blocked_reason).to eq(
        { key: "landing_start_blocked_retrying", params: { retry_at: (last + 10.minutes).iso8601 } }
      )
    end

    it "ignores landing failures from before the current approval" do
      fail_landing!(flaky, finished_at: 3.hours.ago)
      fail_landing!(flaky, finished_at: 150.minutes.ago)
      fail_landing!(flaky, finished_at: 1.minute.ago)

      workflow = described_class.call

      expect(workflow.job).to eq(flaky)
    end
  end

  it "does not let a stale landing row block the recurring queue tick" do
    stale_landing = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    stale_landing.start_landing!
    stale_landing.save!
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)

    workflow = described_class.call

    expect(workflow).to have_attributes(job: ready, trigger_kind: "auto_merge")
    expect(ready.reload).to be_landing
    expect(stale_landing.reload).to be_landing
  end

  it "uses the newest landing-start blocker when deciding whether to skip a retry" do
    blocked = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    retry_at = 10.minutes.from_now
    blocked.update!(landing_failure_code: LandingFailureCode::LANDING_START_BLOCKED, landing_failure_reason: "landing start blocked: workflow admission budget")
    Workflow.create!(
      job: blocked,
      trigger_kind: "auto_merge",
      state: "failed",
      failure_reason: "landing start blocked: workflow admission budget",
      artifacts: {
        "start_blocked_reason" => "landing start blocked: workflow admission budget",
        "start_blocked_next_check_at" => 1.minute.ago.iso8601
      }
    )
    Workflow.create!(
      job: blocked,
      trigger_kind: "auto_merge",
      state: "failed",
      failure_reason: "landing start blocked: workflow admission budget",
      artifacts: {
        "start_blocked_reason" => "landing start blocked: workflow admission budget",
        "start_blocked_next_check_at" => retry_at.iso8601
      }
    )

    workflow = described_class.call

    expect(workflow.job).to eq(ready)
    expect(blocked.reload).to be_approved
    entry = described_class.entries(Job.where(id: blocked.id)).first
    expect(entry.blocked_reason).to eq(
      { key: "landing_start_blocked_retrying", params: { retry_at: retry_at.iso8601 } }
    )
  end

  it "keeps jobs with requested changes out of the landing queue entirely" do
    requested_changes = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    requested_changes.update!(
      needs_attention: true,
      needs_attention_reason: Job::REQUESTED_CHANGES_ATTENTION_REASON,
      needs_attention_since: Time.current,
      landing_queue_position: 1,
      landing_queue_entry_position: 1,
      landing_queue_blocked_reason: { key: "review_requested_changes" },
      landing_queue_entry_key: "job:#{requested_changes.id}",
      landing_queue_cached_at: Time.current
    )

    entries = described_class.refresh_snapshot!(Job.landing_queue)
    workflow = described_class.call

    expect(entries.map(&:job)).to eq([ ready ])
    expect(workflow.job).to eq(ready)
    expect(ready.reload).to be_landing
    expect(requested_changes.reload).to be_approved
    expect(requested_changes.landing_queue_position).to be_nil
    expect(requested_changes.landing_queue_entry_position).to be_nil
    expect(requested_changes.landing_queue_blocked_reason).to be_nil
    expect(requested_changes.landing_queue_entry_key).to be_nil
    expect(requested_changes.landing_queue_cached_at).to be_nil
  end

  it "shows active admission-blocked landing workflows as retrying without failing the job" do
    blocked = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    retry_at = 10.minutes.from_now
    blocked.start_landing!
    blocked.save!
    workflow = Workflow.create!(
      job: blocked,
      trigger_kind: "auto_merge",
      state: "queued",
      artifacts: {
        "start_blocked_reason" => "landing start blocked: workflow admission budget",
        "start_blocked_next_check_at" => retry_at.iso8601
      }
    )
    attach_work_unit(
      workflow,
      state: "blocked",
      blocked_reason: "admission_control",
      blocked_details: { "start_blocked_reason" => "landing start blocked: workflow admission budget" },
      blocked_until: retry_at
    )

    workflow = described_class.call

    expect(workflow).to be_nil
    expect(blocked.reload).to be_landing
    expect(blocked.landing_failure_reason).to be_nil
    expect(ready.reload).to be_approved
    entry = described_class.entries(Job.where(id: blocked.id)).first
    expect(entry.blocked_reason).to eq(
      { key: "landing_start_blocked_retrying", params: { retry_at: retry_at.iso8601 } }
    )
  end

  it "lets a fix-main Job preempt a landing workflow paused by broken main" do
    blocked = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    blocked.start_landing!
    blocked.save!
    blocked_workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: blocked)
    WorkUnits::WorkflowBlockProjection.record!(
      blocked_workflow,
      start_blocked_reason: StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
      blocked_until: 10.minutes.from_now
    )
    fix_job = Factories.job_record(
      user: user,
      repository: repository,
      kind: "direct",
      issue_number: nil,
      issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
      issue_body: "Restore main.",
      pr_number: 123,
      priority: "urgent",
      state: "implemented"
    )
    fix_job.approve!(via: "operator")
    fix_job.update!(approved_at: 1.minute.ago, github_mergeable_state: "clean", mergeability_checked_at: Time.current)
    repository.update!(ci_health: "broken", landing_paused: true)

    workflow = described_class.call

    expect(workflow).to be_present
    expect(workflow.job).to eq(fix_job)
    expect(workflow.trigger_kind).to eq("auto_merge")
    expect(fix_job.reload).to be_landing
    # The blocked landing is parked, never failed: it keeps its place and its
    # start block, and the repository slot goes to the repair.
    expect(blocked.reload).to be_landing
    expect(blocked_workflow.reload).to be_queued
    expect(WorkUnits::StartBlock.for(blocked_workflow).blocked_for?(StepDispatcher::MAIN_HEALTH_BLOCK_REASON)).to be(true)
  end

  it "lets an urgent Job preempt a landing workflow paused by urgent-job admission" do
    blocked = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    blocked.start_landing!
    blocked.save!
    blocked_workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: blocked)
    WorkUnits::WorkflowBlockProjection.record!(
      blocked_workflow,
      start_blocked_reason: StepDispatcher::URGENT_BLOCK_REASON,
      blocked_until: 10.minutes.from_now
    )
    urgent = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    urgent.update!(priority: "urgent")

    workflow = described_class.call

    expect(workflow).to be_present
    expect(workflow.job).to eq(urgent)
    expect(workflow.trigger_kind).to eq("auto_merge")
    expect(urgent.reload).to be_landing
    expect(blocked.reload).to be_landing
    expect(blocked_workflow.reload).to be_queued
    expect(blocked_workflow.work_unit).to be_blocked
  end

  it "lets an urgent Job preempt a landing workflow paused only through WorkUnit state" do
    blocked = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    blocked.start_landing!
    blocked.save!
    blocked_workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: blocked)
    blocked_workflow.work_unit.block!(
      reason: "urgent_job_active",
      blocked_until: 10.minutes.from_now,
      details: { "preempted_by_job_id" => 999 }
    )
    urgent = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    urgent.update!(priority: "urgent")

    workflow = described_class.call

    expect(workflow).to be_present
    expect(workflow.job).to eq(urgent)
    expect(workflow.trigger_kind).to eq("auto_merge")
    expect(urgent.reload).to be_landing
    expect(blocked.reload).to be_landing
    expect(blocked_workflow.reload).to be_queued
    expect(blocked_workflow.work_unit).to be_blocked
  end

  it "does not dispatch a second landing workflow for a job that already has one active" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    job.start_landing!
    job.save!
    existing = Workflows::AutoMerge.instantiate(job: job)

    expect {
      described_class.new.try_land!(job)
    }.not_to change { Workflow.where(job: job, trigger_kind: "auto_merge").count }

    expect(existing.reload).to be_queued
    expect(job.reload).to be_landing
  end

  it "retries a landing-start blocker after its backoff expires" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    job.update!(landing_failure_code: LandingFailureCode::LANDING_START_BLOCKED, landing_failure_reason: "landing start blocked: workflow admission budget")
    Workflow.create!(
      job: job,
      trigger_kind: "auto_merge",
      state: "failed",
      failure_reason: "landing start blocked: workflow admission budget",
      artifacts: {
        "start_blocked_reason" => "landing start blocked: workflow admission budget",
        "start_blocked_next_check_at" => 1.minute.ago.iso8601
      }
    )

    workflow = described_class.call

    expect(workflow.job).to eq(job)
    expect(job.reload).to be_landing
    expect(job.landing_failure_reason).to be_nil
  end

  it "places stack parents before children in landing queue positions" do
    child = queue_job(issue_number: 2, approved_at: 2.minutes.ago)
    parent = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    child.update!(parent_job: parent)

    entries = described_class.entries(Job.where(id: [ child.id, parent.id ]))

    expect(entries.map(&:job_id)).to eq([ parent.id, child.id ])
    expect(entries.map(&:position)).to eq([ 1, 2 ])
  end

  it "places explicit Job dependencies before dependents in landing queue positions" do
    dependent = queue_job(issue_number: 2, approved_at: 2.minutes.ago)
    prerequisite = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    JobDependency.create!(job: dependent, depends_on_job: prerequisite, source: "manual")

    entries = described_class.entries(Job.where(id: [ dependent.id, prerequisite.id ]))

    expect(entries.map(&:job_id)).to eq([ prerequisite.id, dependent.id ])
    expect(entries.map(&:position)).to eq([ 1, 2 ])
  end

  it "collects transitive unmerged blockers and dependency edges for each landing unit" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    approved = queue_job(issue_number: 3, approved_at: 1.minute.ago, epic: epic)
    blocker = Factories.job_record(user: user, repository: repository, issue_number: 2, state: "implemented", pr_number: 2)
    root_blocker = Factories.job_record(user: user, repository: repository, issue_number: 1, state: "queued", pr_number: 1)
    merged = queue_job(issue_number: 4, approved_at: 2.minutes.ago)
    merged.update!(state: "closed", closure_reason: "pr_merged")
    JobDependency.create!(job: approved, depends_on_job: blocker, source: "manual", created_by_user: user)
    JobDependency.create!(job: blocker, depends_on_job: root_blocker, source: "manual", created_by_user: user)
    JobDependency.create!(job: approved, depends_on_job: merged, source: "manual", created_by_user: user)

    unit = described_class.landing_units(Job.where(id: approved.id)).sole

    expect(unit.key).to eq("epic:#{epic.id}")
    expect(unit.job_ids).to eq([ approved.id ])
    expect(unit.blocker_jobs.map(&:id)).to eq([ root_blocker.id, blocker.id ])
    expect(unit.dependency_edges).to contain_exactly(
      { from_job_id: root_blocker.id, to_job_id: blocker.id },
      { from_job_id: blocker.id, to_job_id: approved.id }
    )
  end

  it "includes unapproved Epic siblings as landing unit blockers" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    approved = queue_job(issue_number: 1, approved_at: 1.minute.ago, epic: epic)
    sibling = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 2,
      state: "implemented",
      pr_number: 2
    )

    unit = described_class.landing_units(Job.where(id: approved.id)).sole

    expect(unit.key).to eq("epic:#{epic.id}")
    expect(unit.job_ids).to eq([ approved.id ])
    expect(unit.blocker_jobs.map(&:id)).to eq([ sibling.id ])
    expect(unit.dependency_edges).to be_empty
  end

  it "groups Epic jobs together in landing queue positions" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    epic_child = queue_job(issue_number: 2, approved_at: 3.minutes.ago, epic: epic)
    loose = queue_job(issue_number: 3, approved_at: 2.minutes.ago)
    epic_parent = queue_job(issue_number: 1, approved_at: 1.minute.ago, epic: epic)
    epic_child.update!(parent_job: epic_parent)

    entries = described_class.entries(Job.where(id: [ epic_child.id, loose.id, epic_parent.id ]))

    expect(entries.map(&:job_id)).to eq([ epic_parent.id, epic_child.id, loose.id ])
    expect(entries.map(&:position)).to eq([ 1, 2, 3 ])
  end

  it "keeps cross-unit dependencies ahead of grouped Epic jobs" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    epic_ready = queue_job(issue_number: 1, approved_at: 4.minutes.ago, epic: epic)
    prerequisite = queue_job(issue_number: 2, approved_at: 3.minutes.ago)
    epic_dependent = queue_job(issue_number: 3, approved_at: 2.minutes.ago, epic: epic)
    JobDependency.create!(job: epic_dependent, depends_on_job: prerequisite, source: "manual")

    entries = described_class.entries(Job.where(id: [ epic_ready.id, prerequisite.id, epic_dependent.id ]))

    expect(entries.map(&:job_id)).to eq([ prerequisite.id, epic_ready.id, epic_dependent.id ])
    expect(entries.map(&:position)).to eq([ 1, 2, 3 ])
  end

  it "keeps dependency-blocked Jobs approved and lands the next eligible Job" do
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 1, state: "queued", pr_number: 1)
    blocked = queue_job(issue_number: 2, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 3, approved_at: 1.minute.ago)
    JobDependency.create!(job: blocked, depends_on_job: prerequisite, source: "manual")

    workflow = described_class.call

    expect(workflow.job).to eq(ready)
    expect(blocked.reload).to be_approved
    entry = described_class.entries(Job.where(id: blocked.id)).first
    expect(entry.blocked_reason).to eq({ key: "waiting_to_merge", params: { slug: prerequisite.slug } })
  end

  it "uses a deployment-stage blocker reason for deploy-stage dependencies" do
    stage = SyrusYml::DeploymentStage.new(name: "production", label: "Production", tag: "production", tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
    )
    prerequisite = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 1,
      pr_number: 1,
      state: "closed",
      closure_reason: "pr_merged",
      landed_sha: "abc123"
    )
    blocked = queue_job(issue_number: 2, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 3, approved_at: 1.minute.ago)
    JobDependency.create!(
      job: blocked,
      depends_on_job: prerequisite,
      source: "manual",
      satisfaction_mode: "deployment_stage",
      required_deployment_stage_name: "production"
    )

    workflow = described_class.call

    expect(workflow.job).to eq(ready)
    entry = described_class.entries(Job.where(id: blocked.id)).first
    expect(entry.blocked_reason).to eq({ key: "waiting_for_deployment_stage", params: { slug: prerequisite.slug, stage: "production" } })
  end

  it "explains when an approved Job is waiting for durable landing evidence" do
    prerequisite = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 1,
      state: "closed",
      closure_reason: "pr_merged"
    )
    blocked = queue_job(issue_number: 2, approved_at: 2.minutes.ago)
    JobDependency.create!(
      job: blocked,
      depends_on_job: prerequisite,
      source: "manual",
      satisfaction_mode: "landed"
    )

    entry = described_class.entries(Job.where(id: blocked.id)).first

    expect(entry.blocked_reason).to eq({ key: "waiting_for_landing", params: { slug: prerequisite.slug } })
  end

  it "explains when an approved Job is waiting for an Epic dependency" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    blocked = queue_job(issue_number: 2, approved_at: 2.minutes.ago)
    JobDependency.create!(job: blocked, depends_on_epic: epic, source: "manual")

    entry = described_class.entries(Job.where(id: blocked.id)).first

    expect(entry.blocked_reason).to eq({ key: "waiting_epic_to_complete", params: { number: epic.number } })
  end

  it "does not process paused users but resumes when unpaused" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    user.update!(landing_paused: true)

    expect(described_class.call).to be_nil
    expect(job.reload).to be_approved

    user.update!(landing_paused: false)
    expect(described_class.call.job).to eq(job)
  end

  it "does not transition manually paused approved Jobs into landing" do
    paused = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    paused.pause_manually!(by_user: user)

    workflow = described_class.call

    expect(workflow.job).to eq(ready)
    expect(paused.reload).to be_approved
    entry = described_class.entries(Job.where(id: paused.id)).first
    expect(entry.blocked_reason).to eq({ key: "manual_pause" })
  end

  it "blocks approved Jobs when the repository has landing_paused set and main is broken" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    repository.update!(ci_health: "broken", landing_paused: true)

    expect(described_class.call).to be_nil
    expect(job.reload).to be_approved

    entry = described_class.entries(Job.where(id: job.id)).first
    expect(entry.blocked_reason).to eq({ key: "landing_paused_main_broken" })
  end

  it "does not block approved Jobs for broken main under isolate-unrelated-failures policy" do
    repository.update!(risk_profile: "standard")
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    repository.update!(ci_health: "broken", landing_paused: true)

    workflow = described_class.call

    expect(workflow.job).to eq(job)
    expect(job.reload).to be_landing
  end

  it "does not block approved Jobs for broken main when the repository pause policy is disabled" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    repository.update!(ci_health: "broken", landing_paused: true, main_branch_repair_blocks_work: false)

    workflow = described_class.call

    expect(workflow.job).to eq(job)
    expect(job.reload).to be_landing
  end

  it "does not block approved Jobs solely because main health is inconclusive" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    repository.update!(ci_health: "not_configured", grader_health: "inconclusive", landing_paused: true)

    workflow = described_class.call

    expect(workflow.job).to eq(job)
    expect(job.reload).to be_landing
  end

  it "does not block approved Jobs solely because main health is unknown" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    repository.update!(ci_health: "unknown", grader_health: "unknown", landing_paused: true)

    workflow = described_class.call

    expect(workflow.job).to eq(job)
    expect(job.reload).to be_landing
  end

  it "does not block approved Jobs when repository health enforcement is disabled" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    repository.update!(main_branch_health_enabled: false, ci_health: "broken", landing_paused: true)

    workflow = described_class.call

    expect(workflow.job).to eq(job)
    expect(job.reload).to be_landing
  end

  it "lets a fix-main direct Job land while repository landing is paused for broken main" do
    fix_job = Factories.job_record(
      user: user,
      repository: repository,
      kind: "direct",
      issue_number: nil,
      issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
      issue_body: "Restore main.",
      pr_number: 123,
      state: "implemented"
    )
    fix_job.approve!(via: "operator")
    fix_job.update!(approved_at: 1.minute.ago, github_mergeable_state: "clean", mergeability_checked_at: Time.current)
    repository.update!(ci_health: "broken", landing_paused: true)

    workflow = described_class.call

    expect(workflow).to be_present
    expect(workflow.job).to eq(fix_job)
    expect(workflow.trigger_kind).to eq("auto_merge")
    expect(fix_job.reload).to be_landing
  end

  it "resumes landing for a repository once repository.landing_paused is cleared" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    repository.update!(ci_health: "broken", landing_paused: true)

    expect(described_class.call).to be_nil

    repository.update!(landing_paused: false)
    expect(described_class.call.job).to eq(job)
  end

  it "blocks approved Jobs after a no-op rebase while GitHub still reports unmergeable" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    job.update!(pr_mergeable: false)
    Workflows::Rebase.instantiate(job: job).update!(
      state: "succeeded",
      artifacts: {
        "auto_rebase_result" => {
          "reason" => "rebased",
          "changed" => false,
          "post_sha" => "abc",
          "base_sha" => "base"
        }
      }
    )

    expect(described_class.call).to be_nil
    expect(job.reload).to be_approved
    entry = described_class.entries(Job.where(id: job.id)).first
    expect(entry.blocked_reason).to eq({ key: "waiting_github_mergeability_noop" })
  end

  it "briefly blocks approved Jobs after an unknown GitHub mergeability preflight passed locally" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    job.update!(
      github_mergeable_state: "unknown",
      mergeability_checked_at: Time.current,
      local_mergeable: true,
      local_mergeable_state: "clean"
    )

    expect(described_class.call).to be_nil
    expect(job.reload).to be_approved
    entry = described_class.entries(Job.where(id: job.id)).first
    expect(entry.blocked_reason).to eq({ key: "waiting_github_mergeability" })
  end

  it "refreshes approved Jobs after the GitHub mergeability cooldown expires" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    job.update!(
      github_mergeable_state: "unknown",
      mergeability_checked_at: described_class::MERGEABILITY_RECHECK_DELAY.ago - 1.second,
      local_mergeable: true,
      local_mergeable_state: "clean"
    )

    expect {
      expect(described_class.call).to be_nil
    }.to have_enqueued_job(PollMergeStateJob).with(job.id)
    expect(job.reload).to be_approved
  end

  it "blocks approved Jobs whose rebase cap is exhausted while GitHub still reports unmergeable" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    job.update!(pr_mergeable: false, landing_failure_reason: "auto_merge: dirty and rebase cap reached")
    RebaseAttemptGuard::ATTEMPT_CAP.times do
      workflow = Workflows::Rebase.instantiate(job: job)
      workflow.steps.find_by!(kind: "agent_rebase").update!(state: "failed")
      workflow.update!(state: "failed")
    end

    expect {
      expect(described_class.call).to be_nil
    }.not_to change { job.workflows.where(trigger_kind: "auto_merge").count }

    expect(job.reload).to be_approved
    entry = described_class.entries(Job.where(id: job.id)).first
    expect(entry.blocked_reason).to eq({ key: "rebase_cap_reached" })
  end

  # Regression: an approved Job whose PR needs a rebase while every rebase
  # slot of the repository is held by runnable work had no blocked_reason --
  # `land` rolled back on mergeability and the merge-state poll declined at
  # the cap with only a log line (formal/SyrusModel/ApprovedProgress.lean).
  describe "waiting for a rebase slot" do
    def hold_rebase_slots!(count)
      count.times.map do |index|
        other = Factories.job_record(user: user, repository: repository, issue_number: 100 + index,
                                     pr_number: 100 + index, state: "implemented",
                                     branch_name: "syrus/issue-#{100 + index}")
        RebaseWorkflowSelector.instantiate(job: other)
      end
    end

    %w[behind dirty].each do |mergeable_state|
      it "names the wait for a #{mergeable_state} PR while every rebase slot is held" do
        job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
        job.update!(github_mergeable_state: mergeable_state, mergeability_checked_at: Time.current)
        hold_rebase_slots!(PollRebaseJob::CONCURRENT_REBASES_PER_REPO)

        entry = described_class.entries(Job.where(id: job.id)).first
        cap = PollRebaseJob::CONCURRENT_REBASES_PER_REPO
        expect(entry.blocked_reason).to eq({ key: "waiting_rebase_slot", params: { held: cap, cap: cap } })
        expect {
          expect(described_class.call).to be_nil
        }.not_to change { job.workflows.where(trigger_kind: "auto_merge").count }
        expect(job.reload).to be_approved
        expect(job.landing_queue_blocked_reason).to eq({ "key" => "waiting_rebase_slot", "params" => { "held" => cap, "cap" => cap } })
      end
    end

    it "has no slot wait while a rebase slot is free" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update!(github_mergeable_state: "behind", mergeability_checked_at: Time.current)
      hold_rebase_slots!(PollRebaseJob::CONCURRENT_REBASES_PER_REPO - 1)

      expect(described_class.entries(Job.where(id: job.id)).first.blocked_reason).to be_nil
    end

    it "does not count paused rebases as holding a slot" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update!(github_mergeable_state: "behind", mergeability_checked_at: Time.current)
      hold_rebase_slots!(PollRebaseJob::CONCURRENT_REBASES_PER_REPO).each do |workflow|
        workflow.work_unit.update!(state: "blocked", blocked_reason: WorkUnits::Gates::ManualPause::REASON)
      end

      expect(described_class.entries(Job.where(id: job.id)).first.blocked_reason).to be_nil
    end

    it "does not name a slot wait for a clean PR" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      hold_rebase_slots!(PollRebaseJob::CONCURRENT_REBASES_PER_REPO)

      expect(described_class.entries(Job.where(id: job.id)).first.blocked_reason).to be_nil
    end
  end

  it "clears a stale landing failure reason when a Job starts landing again" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    job.update!(landing_failure_reason: "old landing failure")

    workflow = described_class.call

    expect(workflow.job).to eq(job)
    expect(job.reload).to be_landing
    expect(job.landing_failure_reason).to be_nil
  end

  it "holds approved epic jobs until every open sibling is approved" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    approved = queue_job(issue_number: 1, approved_at: 1.minute.ago, epic: epic)
    Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 2,
      pr_number: 2,
      state: "implemented"
    )

    expect(described_class.call).to be_nil
    expect(approved.reload).to be_approved
    entry = described_class.entries(Job.where(id: approved.id)).first
    expect(entry.blocked_reason).to eq({ key: "waiting_epic_siblings" })
    expect(entry.waiting_for_jobs.map(&:issue_number)).to eq([ 2 ])
  end

  it "fetches an Epic's sibling jobs once per entries() call, not once per sibling-facing check" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    first = queue_job(issue_number: 1, approved_at: 2.minutes.ago, epic: epic)
    second = queue_job(issue_number: 2, approved_at: 1.minute.ago, epic: epic)

    lookups = lambda do |jobs|
      entries = nil
      queries = capture_sql { entries = described_class.entries(Job.where(id: jobs.map(&:id))) }
      expect(entries.map(&:job_id)).to match_array(jobs.map(&:id))
      [ entries, queries.grep(/FROM [`"]?jobs[`"]? WHERE [`"]?jobs[`"]?\.[`"]?epic_id[`"]? =/i).size ]
    end

    _, single = lookups.call([ first ])
    entries, many = lookups.call([ first, second ])
    expect(many).to eq(single)
    expect(entries.map(&:blocked_reason)).to all(eq({ key: "waiting_epic_merge_train" }))
  end

  it "rechecks Epic siblings when a Job joins an Epic after the queue snapshot" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    first = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    second = queue_job(issue_number: 2, approved_at: 1.minute.ago, epic: epic)
    processor = described_class.new

    snapshot = processor.entries(Job.where(id: second.id))
    expect(snapshot.first.blocked_reason).to eq({ key: "waiting_epic_merge_train" })

    # The train wait is overridden so only the sibling's regression can stop
    # the individual landing already in progress when Epic membership changes.
    joined = false
    allow(first).to receive(:lock!).and_wrap_original do |lock, *args|
      second.update!(state: "implemented")
      Job.where(id: first.id).update_all(
        epic_id: epic.id, landing_blocker_override_key: "waiting_epic_merge_train",
        landing_blocker_override_reason: "operator override", landing_blocker_override_requested_at: Time.current,
        landing_blocker_override_requested_by_user_id: user.id
      )
      lock.call(*args).tap { joined = first.epic_id == epic.id }
    end

    expect { processor.try_land!(first) }.not_to change { first.reload.state }
    expect(joined).to be(true)
  end

  it "treats a WorkUnit lock conflict while landing as a skipped attempt, not a job failure" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    allow(WorkUnits::Launcher).to receive(:instantiate).and_raise(
      WorkUnits::Launcher::LockConflict.new(lock_key: "job:#{job.id}", work_unit: nil)
    )

    expect(described_class.new.try_land!(job)).to be_nil
    expect(job.reload).to be_approved
  end

  it "starts queued epic siblings once their same-epic dependencies are approved" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    first = queue_job(issue_number: 1, approved_at: 3.minutes.ago, epic: epic)
    second = queue_job(issue_number: 2, approved_at: 2.minutes.ago, epic: epic)
    queued = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 3,
      state: "queued"
    )
    # Dependencies first: saving one rechecks the Job's start blocks, which
    # would start an existing queued workflow itself (both are already
    # approved). This example is about the landing queue doing it.
    Factories.legacy_job_dependency(job: queued, depends_on_job: first)
    Factories.legacy_job_dependency(job: queued, depends_on_job: second)
    workflow = Workflows::Initial.instantiate(job: queued)
    attach_work_unit(workflow, state: "queued")
    first_step = workflow.first_step

    expect(first_step.runs.count).to eq(0)

    expect(described_class.call).to be_nil
    expect(first_step.runs.reload.count).to eq(1)
    expect(first.reload).to be_approved
    expect(second.reload).to be_approved
  end

  it "does not preload historical workflows for queued Epic siblings" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    queue_job(issue_number: 1, approved_at: 3.minutes.ago, epic: epic)
    4.times do |i|
      queued = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 10 + i, state: "queued")
      3.times { Workflows::Initial.instantiate(job: queued).update_columns(state: "cancelled") }
    end

    preloads = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      preloads << sql if sql.match?(/FROM [`"]?workflows[`"]? WHERE [`"]?workflows[`"]?\.[`"]?job_id[`"]? IN/i)
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.call
    end

    expect(preloads).to be_empty
  end

  it "ignores closed epic siblings when checking whether every open sibling is approved" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    approved = queue_job(issue_number: 1, approved_at: 1.minute.ago, epic: epic)
    Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 2,
      pr_number: 2,
      state: "closed",
      closure_reason: "pr_merged"
    )

    workflow = described_class.call

    expect(workflow.job).to eq(approved)
    expect(approved.reload).to be_landing
  end

  it "lands approved Jobs in different repositories in the same tick" do
    other_repository = Factories.repository(user: user, auto_merge_enabled: true, name: "other")
    first = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    second = queue_job(issue_number: 2, approved_at: 1.minute.ago, repository: other_repository)

    workflow = described_class.call

    expect(workflow.job).to eq(first)
    expect(first.reload).to be_landing
    expect(second.reload).to be_landing
    expect(Workflow.where(trigger_kind: "auto_merge").pluck(:job_id)).to contain_exactly(first.id, second.id)
  end

  it "lands only the oldest approved Job per repository in the same tick" do
    older = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    newer = queue_job(issue_number: 2, approved_at: 1.minute.ago)

    workflow = described_class.call

    expect(workflow.job).to eq(older)
    expect(older.reload).to be_landing
    expect(newer.reload).to be_approved
  end

  it "lands an approved Job from another repository while a repository is already landing" do
    other_repository = Factories.repository(user: user, auto_merge_enabled: true, name: "other")
    landing = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago, repository: other_repository)
    landing.start_landing!
    landing.save!

    workflow = described_class.call

    expect(workflow.job).to eq(ready)
    expect(ready.reload).to be_landing
  end

  it "skips an approved Job whose repository is already landing" do
    landing = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    landing.start_landing!
    landing.save!
    WorkUnits::Launcher.instantiate(kind: "auto_merge", job: landing).work_unit.update!(state: "running")

    expect(described_class.call).to be_nil
    expect(ready.reload).to be_approved
  end

  it "skips an approved Job whose repository is owned by an active landing WorkUnit lock" do
    owner = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 1,
      state: "implemented",
      pr_number: 101,
      branch_name: "syrus/issue-1"
    )
    workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: owner)
    workflow.work_unit.update!(state: "running")
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)

    expect(described_class.call).to be_nil
    expect(ready.reload).to be_approved
  end

  it "keeps an active landing Job numbered ahead of approved Jobs while its start blocker retries" do
    landing = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    retry_at = 5.minutes.from_now
    landing.start_landing!
    landing.save!
    workflow = Workflow.create!(
      job: landing,
      trigger_kind: "auto_merge",
      state: "running",
      artifacts: {
        "start_blocked_reason" => "landing start blocked: workflow admission budget",
        "start_blocked_next_check_at" => retry_at.iso8601
      }
    )
    attach_work_unit(
      workflow,
      state: "blocked",
      blocked_reason: "admission_control",
      blocked_details: { "start_blocked_reason" => "landing start blocked: workflow admission budget" },
      blocked_until: retry_at
    )

    described_class.refresh_snapshot!(Job.where(id: [ landing.id, ready.id ]))

    expect(landing.reload.landing_queue_position).to eq(1)
    expect(landing.landing_queue_blocked_reason).to eq(
      { "key" => "landing_start_blocked_retrying", "params" => { "retry_at" => retry_at.iso8601 } }
    )
    expect(ready.reload.landing_queue_position).to eq(2)
  end

  it "does not rewrite unchanged cached queue snapshots" do
    ready = queue_job(issue_number: 1, approved_at: 1.minute.ago)

    described_class.refresh_snapshot!(Job.where(id: ready.id))
    first_cached_at = ready.reload.landing_queue_cached_at

    travel_to 1.minute.from_now do
      described_class.refresh_snapshot!(Job.where(id: ready.id))
    end

    expect(ready.reload.landing_queue_cached_at.to_i).to eq(first_cached_at.to_i)
  end

  describe "priority ordering" do
    it "lands an urgent approved Job ahead of older medium and low Jobs" do
      low = queue_job(issue_number: 1, approved_at: 10.minutes.ago).tap { |j| j.update!(priority: "low") }
      medium = queue_job(issue_number: 2, approved_at: 5.minutes.ago)
      urgent = queue_job(issue_number: 3, approved_at: 1.minute.ago).tap { |j| j.update!(priority: "urgent") }

      workflow = described_class.call

      expect(workflow.job).to eq(urgent)
      expect(urgent.reload).to be_landing
      expect(medium.reload).to be_approved
      expect(low.reload).to be_approved
    end

    it "orders entries and cached positions by priority before FIFO approval time" do
      low = queue_job(issue_number: 1, approved_at: 10.minutes.ago).tap { |j| j.update!(priority: "low") }
      high = queue_job(issue_number: 2, approved_at: 1.minute.ago).tap { |j| j.update!(priority: "high") }
      medium = queue_job(issue_number: 3, approved_at: 5.minutes.ago)
      urgent = queue_job(issue_number: 4, approved_at: 30.seconds.ago).tap { |j| j.update!(priority: "urgent") }

      entries = described_class.refresh_snapshot!(Job.where(id: [ low.id, high.id, medium.id, urgent.id ]))

      expect(entries.map(&:job_id)).to eq([ urgent.id, high.id, medium.id, low.id ])
      expect(urgent.reload.landing_queue_entry_position).to eq(1)
      expect(high.reload.landing_queue_entry_position).to eq(2)
      expect(medium.reload.landing_queue_entry_position).to eq(3)
      expect(low.reload.landing_queue_entry_position).to eq(4)
    end

    it "records landing queue activity only when the cached snapshot changes" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)

      WorkflowActivity.synchronously do
        described_class.refresh_snapshot!(Job.where(id: job.id))
        described_class.refresh_snapshot!(Job.where(id: job.id))
      end

      events = WorkflowActivityEvent.where(job_id: job.id, event_type: "landing_queue_changed")
      expect(events.count).to eq(1)
      expect(events.first.metadata.dig("after", "landing_queue_entry_position")).to eq(1)
    end

    it "keeps dependency prerequisites ahead of urgent dependents" do
      dependent = queue_job(issue_number: 2, approved_at: 1.minute.ago).tap { |j| j.update!(priority: "urgent") }
      prerequisite = queue_job(issue_number: 1, approved_at: 10.minutes.ago)
      JobDependency.create!(job: dependent, depends_on_job: prerequisite, source: "manual")

      entries = described_class.entries(Job.where(id: [ dependent.id, prerequisite.id ]))
      workflow = described_class.call

      expect(entries.map(&:job_id)).to eq([ prerequisite.id, dependent.id ])
      expect(workflow.job).to eq(prerequisite)
      expect(prerequisite.reload).to be_landing
      expect(dependent.reload).to be_approved
    end

    it "uses priority-aware order for rebase prefetch depth" do
      low = queue_job(issue_number: 1, approved_at: 10.minutes.ago).tap { |j| j.update!(priority: "low") }
      queue_job(issue_number: 2, approved_at: 5.minutes.ago)
      urgent = queue_job(issue_number: 3, approved_at: 1.minute.ago).tap { |j| j.update!(priority: "urgent") }

      expect(described_class.rebase_prefetch_candidate?(urgent, depth: 1)).to be(true)
      expect(described_class.rebase_prefetch_candidate?(low, depth: 1)).to be(false)
    end
  end

  # Regression: an approved Job on a repo without auto_merge_enabled
  # used to be picked up by the queue, transitioned to :landing,
  # then immediately failed at AutoMergeGate ("repository has not
  # enabled auto-merge") — which fail_landing'd and wiped the
  # approved_at. blockage_for now catches this so the Job stays
  # approved with a clear blocked_reason until the repo is configured.
  it "blocks approved Jobs whose repository does not have auto-merge enabled" do
    disabled_repo = Factories.repository(user: user, auto_merge_enabled: false)
    job = Factories.job_record(user: user, repository: disabled_repo, issue_number: 1,
                                pr_number: 1, state: "implemented").tap do |j|
      j.approve!(via: "github_review")
    end

    expect(described_class.call).to be_nil
    expect(job.reload).to be_approved
    entry = described_class.entries(Job.where(id: job.id)).first
    expect(entry.blocked_reason).to eq({ key: "auto_merge_not_enabled" })
  end

  # NY56 (B): a rule's approval does not land while a visual-review evidence
  # warning stands; a person's approval, or dismissing the warning, does.
  describe "while a visual-review evidence warning is pending" do
    def warned_job(via:)
      job = Factories.job_record(user: user, repository: repository, issue_number: 1, pr_number: 1, state: "implemented")
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded")
      warning = WorkflowWarning.create!(
        job: job, workflow: workflow, kind: VisualReviewEvidenceGuard::WARNING_KIND,
        title: "Visual review completed with blocked evidence", severity: "medium", state: "pending"
      )
      job.approve!(via: via)
      [ job, warning ]
    end

    it "holds a rule-approved Job" do
      job, warning = warned_job(via: "auto_rule")

      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "evidence_warning_pending", params: { warning_ids: [ warning.id ] } })
    end

    # An override is a decision about one warning. One granted for a warning
    # that was then dismissed stays unused on the Job; it must not let a later
    # warning through unseen.
    it "does not let an override for an earlier warning release a later one" do
      job, earlier = warned_job(via: "auto_rule")
      job.update_columns(landing_blocker_override_key: "evidence_warning_pending",
                         landing_blocker_override_params: { "warning_ids" => [ earlier.id ] })
      earlier.dismiss!
      later = WorkflowWarning.create!(
        job: job, workflow: earlier.workflow, kind: VisualReviewEvidenceGuard::WARNING_KIND,
        title: "Visual review completed with blocked evidence", severity: "medium", state: "pending"
      )

      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "evidence_warning_pending", params: { warning_ids: [ later.id ] } })
    end

    it "lets an override for the pending warning release it" do
      job, warning = warned_job(via: "auto_rule")
      job.update_columns(landing_blocker_override_key: "evidence_warning_pending",
                         landing_blocker_override_params: { "warning_ids" => [ warning.id ] })

      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason.to_h[:key]).not_to eq("evidence_warning_pending")
    end

    it "releases it once the warning is dismissed" do
      job, warning = warned_job(via: "auto_rule")
      warning.dismiss!

      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason.to_h[:key]).not_to eq("evidence_warning_pending")
    end

    it "does not hold a Job a person approved" do
      job, = warned_job(via: "operator")

      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason.to_h[:key]).not_to eq("evidence_warning_pending")
    end
  end

  it "uses a matching landing blocker override exactly once" do
    blocked = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
    ready = queue_job(issue_number: 2, approved_at: 1.minute.ago)
    user.update!(landing_paused: true)
    blocked.update!(
      landing_blocker_override_key: "landing_paused",
      landing_blocker_override_reason: "operator verified pause metadata is stale",
      landing_blocker_override_requested_at: Time.current,
      landing_blocker_override_requested_by_user_id: user.id
    )

    workflow = described_class.call

    expect(workflow.job).to eq(blocked)
    expect(blocked.reload).to be_landing
    expect(blocked.landing_blocker_override_used_at).to be_present
    expect(ready.reload).to be_approved
  end

  # pr_check_gate = "none": a repository whose own graders already cover its CI
  # stops letting CI decide landing. It has to cover both check gates -- the Job's own
  # state and its Epic siblings' -- or it is a no-op for Epic children, which
  # are the Jobs it exists for: one red sibling holds the whole Epic.
  describe "pr_check_gate" do
    it "still blocks on failing PR checks by default" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update!(pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current)

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).to eq({ key: "pr_checks_failing", params: { slug: job.slug } })
    end

    it "does not block on failing PR checks when the repository opts out" do
      repository.update!(pr_check_gate: "none")
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update!(pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current)

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).to be_nil
    end

    it "does not block on pending PR checks when the repository opts out" do
      repository.update!(pr_check_gate: "none")
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update!(pr_checks_sha: "abc123", pr_checks_state: "pending", pr_checks_checked_at: Time.current)

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).to be_nil
    end

    it "stops one red Epic sibling from holding the rest of the Epic" do
      epic = Factories.epic(user: user, repository: repository)
      # Otherwise waiting_epic_release precedes the checks gate and the example
      # never reaches the behaviour under test.
      epic.update_columns(state: "in_progress")
      clean = queue_job(issue_number: 1, approved_at: 2.minutes.ago, epic: epic)
      red = queue_job(issue_number: 2, approved_at: 1.minute.ago, epic: epic)
      red.update!(pr_checks_sha: "def456", pr_checks_state: "failing", pr_checks_checked_at: Time.current)

      held = described_class.entries(Job.where(id: clean.id)).first
      expect(held.blocked_reason&.fetch(:key)).to eq("pr_checks_failing")

      repository.update!(pr_check_gate: "none")

      # Released from the sibling's checks and on to the next gate: the Job is
      # now an eligible Epic member waiting for the merge train to collect it,
      # which is the whole point -- the train is what repairs the integration
      # branch, and the checks gate was what kept it from ever starting.
      released = described_class.entries(Job.where(id: clean.id)).first
      expect(released.blocked_reason&.fetch(:key)).to eq("waiting_epic_merge_train")
    end
  end

  # Regression (formal/SyrusModel/LandingOverride.lean): an override is one
  # operator decision about one blocker. Matching by key alone let an unused
  # override granted for one instance of a blocker bypass a different one
  # under the same key (another Job's CI repair, other inherited checks).
  describe "override binding" do
    let(:job) { queue_job(issue_number: 1, approved_at: 1.minute.ago) }

    before { WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job) }

    def override!(params)
      job.update!(
        landing_blocker_override_key: "ci_failure_in_progress",
        landing_blocker_override_params: params,
        landing_blocker_override_reason: "operator reviewed the CI repair",
        landing_blocker_override_requested_at: Time.current,
        landing_blocker_override_requested_by_user_id: user.id
      )
    end

    it "does not let an override for another instance of the blocker bypass this one" do
      override!({ "slug" => "JOB-999999" })

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).to eq({ key: "ci_failure_in_progress", params: { slug: job.slug } })
    end

    it "bypasses the exact blocker it was granted for" do
      override!({ "slug" => job.slug })

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason&.fetch(:key)).to eq("active_workflow")
    end
  end

  it "continues to non-overridable gates after matching an earlier override" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    user.update!(landing_paused: true)
    job.update!(
      pr_checks_sha: "abc123",
      pr_checks_state: "failing",
      pr_checks_checked_at: Time.current,
      landing_blocker_override_key: "landing_paused",
      landing_blocker_override_reason: "operator verified pause metadata is stale",
      landing_blocker_override_requested_at: Time.current,
      landing_blocker_override_requested_by_user_id: user.id
    )

    entry = described_class.entries(Job.where(id: job.id)).first

    expect(entry.blocked_reason).to eq({ key: "pr_checks_failing", params: { slug: job.slug } })
    expect(described_class.call).to be_nil
    expect(job.reload).to be_approved
    expect(job.landing_blocker_override_used_at).to be_nil
  end

  it "does not bypass non-overridable PR check blockers" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
    job.update!(
      pr_checks_sha: "abc123",
      pr_checks_state: "failing",
      pr_checks_checked_at: Time.current,
      landing_blocker_override_key: "pr_checks_failing",
      landing_blocker_override_reason: "incorrect check cache",
      landing_blocker_override_requested_at: Time.current,
      landing_blocker_override_requested_by_user_id: user.id
    )

    expect(described_class.call).to be_nil
    expect(job.reload).to be_approved
    expect(job.landing_blocker_override_used_at).to be_nil
  end

  # Epic atomicity (formal/SyrusModel/EpicAtomicLanding.lean):
  # `waiting_epic_merge_train` is overridable like other blockers, but both
  # landing entry points route an Epic child to its Epic's train before the
  # per-Job path, so an override cannot land one member on its own.
  it "never lands an Epic child on its own, even with an override of the train wait" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    child = queue_job(issue_number: 1, approved_at: 1.minute.ago, epic: epic)
    child.update!(
      landing_blocker_override_key: "waiting_epic_merge_train",
      landing_blocker_override_reason: "operator wants this one out",
      landing_blocker_override_requested_at: Time.current,
      landing_blocker_override_requested_by_user_id: user.id
    )
    allow(MergeTrainDispatcher).to receive(:try_dispatch!).and_return(nil)

    described_class.try_land!(child)
    described_class.call

    expect(child.workflows.where(trigger_kind: %w[auto_merge external_pr_merge])).to be_empty
    expect(MergeTrainDispatcher).to have_received(:try_dispatch!).with(epic).at_least(:once)
    expect(child.reload).to be_approved
  end

  it "classifies every Epic child as waiting for the merge train" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    child = queue_job(issue_number: 1, approved_at: 1.minute.ago, epic: epic)

    entry = described_class.entries(Job.where(id: child.id)).first

    expect(entry.blocked_reason).to eq({ key: "waiting_epic_merge_train" })
  end

  describe "CI cleanliness gate" do
    it "blocks a job with an active ci_failure workflow with a specific message" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job).work_unit.mark_running!

      expect(described_class.call).to be_nil
      expect(job.reload).to be_approved
      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "ci_failure_in_progress", params: { slug: job.slug } })
    end

    it "blocks a job with active ci_failure WorkUnit ownership with a specific message" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      active_work_unit_for(job, kind: "ci_failure")

      expect(described_class.call).to be_nil
      expect(job.reload).to be_approved
      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "ci_failure_in_progress", params: { slug: job.slug } })
    end

    it "blocks a job with a non-ci_failure active workflow using the generic reason" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      WorkUnits::Launcher.instantiate(kind: "pr_comment", job: job).work_unit.mark_running!

      expect(described_class.call).to be_nil
      expect(job.reload).to be_approved
      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "active_workflow" })
    end

    it "blocks a job with non-ci_failure active WorkUnit ownership using the generic reason" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      active_work_unit_for(job, kind: "chat_feedback")

      expect(described_class.call).to be_nil
      expect(job.reload).to be_approved
      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "active_workflow" })
    end

    it "reports active job bundle ownership as queued in bundle" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      workflow = Workflow.create!(job: job, trigger_kind: "merge_train", state: "queued")
      active_work_unit_for(job, kind: "job_bundle", state: "blocked", workflow: workflow)

      expect(described_class.call).to be_nil
      expect(job.reload).to be_approved
      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "queued_in_bundle" })
    end

    it "preloads active workflow triggers for landing queue entries" do
      jobs = 4.times.map do |index|
        queue_job(issue_number: index + 1, approved_at: (index + 1).minutes.ago).tap do |job|
          Workflow.create!(job: job, trigger_kind: "pr_comment", state: "running")
        end
      end

      trigger_queries = lambda do |group|
        queries = capture_sql { described_class.entries(Job.where(id: group.map(&:id))) }
        queries.grep(/FROM [`"]?workflows[`"]?.*trigger_kind/i).size
      end

      expect(trigger_queries.call(jobs)).to be <= trigger_queries.call(jobs.take(1))
    end

    it "blocks a job whose PR checks are cached as failing" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update_columns(pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current)

      expect(described_class.call).to be_nil
      expect(job.reload).to be_approved
      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "pr_checks_failing", params: { slug: job.slug } })
    end

    # 33 Jobs sat behind an identical, non-overridable "PR checks failing" while
    # main was red on the same check. The Job that broke something and the Job
    # that merely inherited a broken base are different situations and now read
    # differently.
    it "distinguishes a failure inherited from the base from one this job introduced" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update_columns(
        pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
        pr_checks_failing_names: [ "rspec" ], mergeability_base_sha: "base-sha"
      )
      MainBranchHealth::HealthCheck.create!(
        repository: job.repository, sha: "base-sha", checked_at: Time.current, source: "ci_poll",
        ci_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
      )
      expect(MainHealthChangedService).to receive(:on_health_change!).with(job.repository)

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason[:key]).to eq("pr_checks_failing_inherited")
      expect(entry.blocked_reason[:params][:checks]).to eq("rspec")
      expect(job.repository.reload.ci_health).to eq("broken")
      expect(job.repository.last_ci_evaluated_sha).to eq("base-sha")
      # Still held -- name matching cannot prove innocence -- but the operator
      # can now override it, which a plain pr_checks_failing never allowed.
      expect(job.reload).to be_approved
      expect(LandingBlockerOverride.overridable?("pr_checks_failing_inherited")).to be(true)
      expect(LandingBlockerOverride.overridable?("pr_checks_failing")).to be(false)
    end

    it "does not overwrite default-branch health or trigger its repair for an inherited failure on another track" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      repository = job.repository
      repository.update!(
        ci_health: "healthy",
        grader_health: "healthy",
        last_health_checked_sha: "release-sha",
        last_ci_evaluated_sha: "release-sha",
        main_branch_repair_enabled: true
      )
      job.update_columns(
        target_branch: "develop",
        pr_checks_sha: "job-sha",
        pr_checks_state: "failing",
        pr_checks_checked_at: Time.current,
        pr_checks_failing_names: [ "rspec" ],
        pr_checks_base_sha: "develop-sha"
      )
      MainBranchHealth::HealthCheck.create!(
        repository: repository,
        branch: "develop",
        sha: "develop-sha",
        checked_at: Time.current,
        source: "ci_poll",
        ci_health: "broken",
        grader_health: "healthy",
        ci_failed_checks: [ { "name" => "rspec" } ]
      )
      expect(MainHealthChangedService).not_to receive(:on_health_change!)
      expect(MainHealthChangedService).not_to receive(:ensure_repair_job!)

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason[:key]).to eq("pr_checks_failing_inherited")
      repository.reload
      expect(repository.ci_health).to eq("healthy")
      expect(repository.last_health_checked_sha).to eq("release-sha")
      expect(repository.last_ci_evaluated_sha).to eq("release-sha")
    end

    # trigger_main_repair_for_inherited_pr_checks used to call
    # MainHealthChangedService.on_health_change! unconditionally on every
    # invocation, even when ci_health was already known broken for the exact
    # same base SHA. on_health_change! is what emits the "main branch broken"
    # notification, and this method runs once per blocked Job whose PR checks
    # inherit a broken base -- so every landing-queue tick re-fired the same
    # notification for every Job stuck on that base SHA, producing duplicate
    # notifications seconds apart.
    it "does not re-trigger on_health_change! for a base SHA that is already known broken" do
      first_job = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
      second_job = queue_job(issue_number: 2, approved_at: 1.minute.ago)
      [ first_job, second_job ].each do |job|
        job.update_columns(
          pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
          pr_checks_failing_names: [ "rspec" ], mergeability_base_sha: "base-sha"
        )
      end
      first_job.repository.update!(
        ci_health: "broken",
        last_health_checked_sha: "base-sha",
        last_ci_evaluated_sha: "base-sha"
      )
      MainBranchHealth::HealthCheck.create!(
        repository: first_job.repository, sha: "base-sha", checked_at: Time.current, source: "ci_poll",
        ci_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
      )
      # The repair check should refresh stale evidence without firing another health transition.
      stub_request(:get, "https://api.github.com/repos/#{repository.slug}/git/refs/heads/#{repository.default_branch}")
        .to_return(headers: { "Content-Type" => "application/json" }, body: { object: { sha: "new-head" } }.to_json)

      expect {
        expect {
          described_class.entries(Job.where(id: [ first_job.id, second_job.id ]))
        }.to have_enqueued_job(PollMainBranchHealthJob).with(repository.id).at_least(:once)
      }.not_to change(Notification, :count)
      expect(repository.jobs.select(&:main_branch_repair?)).to be_empty
    end

    it "lands through an inherited failure when the repository opts in" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.repository.update!(pr_check_gate: "own_only")
      job.update_columns(
        pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
        pr_checks_failing_names: [ "rspec" ], mergeability_base_sha: "base-sha"
      )
      MainBranchHealth::HealthCheck.create!(
        repository: job.repository, sha: "base-sha", checked_at: Time.current, source: "ci_poll",
        ci_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
      )

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).to be_nil
    end

    # The per-Job gate honoured inherited failures while the Epic-sibling gate
    # read raw pr_checks_state, so one broken default branch held every member
    # of every Epic -- each blocked under the OWN-failure key and each naming a
    # different member as the culprit, in pairs pointing at each other.
    it "does not hold an Epic sibling for another member's inherited failure when the repository opts in" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      first = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      second = queue_job(issue_number: 2, approved_at: 1.minute.ago)
      [ first, second ].each { |job| job.update_columns(epic_id: epic.id) }
      repository.update!(pr_check_gate: "own_only")
      MainBranchHealth::HealthCheck.create!(
        repository: repository, sha: "base-sha", checked_at: Time.current, source: "ci_poll",
        ci_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
      )
      [ first, second ].each do |job|
        job.update_columns(
          pr_checks_sha: "head-#{job.id}", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
          pr_checks_failing_names: [ "rspec" ], mergeability_base_sha: "base-sha"
        )
      end

      entries = described_class.entries(Job.where(id: [ first.id, second.id ]))

      keys = entries.map { |entry| entry.blocked_reason&.fetch(:key, nil) }
      expect(keys).not_to include("pr_checks_failing")
      # Positive assertion too: without it this example passes for any reason
      # at all, including an unrelated earlier gate firing first.
      expect(keys).to all(satisfy { |key| key.nil? || !key.to_s.start_with?("pr_checks") })
    end

    # The conservative half: a sibling whose failure is its OWN still holds the
    # Epic, opt-in or not. Landing around a member that genuinely broke
    # something is what the gate is for.
    it "still holds an Epic sibling for another member's own failure" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      first = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      second = queue_job(issue_number: 2, approved_at: 1.minute.ago)
      [ first, second ].each { |job| job.update_columns(epic_id: epic.id) }
      repository.update!(pr_check_gate: "own_only")
      MainBranchHealth::HealthCheck.create!(
        repository: repository, sha: "base-sha", checked_at: Time.current, source: "ci_poll",
        ci_health: "healthy", ci_failed_checks: []
      )
      second.update_columns(
        pr_checks_sha: "head-2", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
        pr_checks_failing_names: [ "rspec" ], mergeability_base_sha: "base-sha"
      )

      entry = described_class.entries(Job.where(id: first.id)).first

      expect(entry.blocked_reason&.fetch(:key, nil)).to eq("pr_checks_failing")
    end

    it "requests a main-health poll and exposes an overridable blocker when base check attribution is unknown" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update_columns(
        pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
        pr_checks_failing_names: [ "rspec" ], pr_checks_base_sha: "base-sha"
      )

      expect {
        @entry = described_class.entries(Job.where(id: job.id)).first
      }.to have_enqueued_job(PollMainBranchHealthJob).with(job.repository_id)

      expect(@entry.blocked_reason).to eq(
        {
          key: "pr_checks_failing_base_unknown",
          params: { slug: job.slug, checks: "rspec", reason: "no_base_health_record" }
        }
      )
      expect(LandingBlockerOverride.overridable?("pr_checks_failing_base_unknown")).to be(true)
    end

    it "refreshes instead of repairing when inherited PR check evidence conflicts with healthy current main" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.repository.update!(
        ci_health: "healthy",
        grader_health: "healthy",
        last_ci_evaluated_sha: "current-main-sha",
        main_branch_repair_enabled: true
      )
      job.update_columns(
        pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
        pr_checks_failing_names: [ "rspec" ], pr_checks_base_sha: "old-base-sha"
      )
      MainBranchHealth::HealthCheck.create!(
        repository: job.repository, sha: "old-base-sha", checked_at: Time.current, source: "ci_poll",
        ci_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
      )
      expect(MainHealthChangedService).not_to receive(:on_health_change!)

      expect {
        @entry = described_class.entries(Job.where(id: job.id)).first
      }.to have_enqueued_job(PollMainBranchHealthJob).with(job.repository_id)
        .and have_enqueued_job(PollRebaseJob).with(job.id, bypass_cache: true)

      expect(@entry.blocked_reason).to eq(
        {
          key: "pr_checks_failing_base_stale",
          params: { slug: job.slug, checks: "rspec", base_sha: "old-base-sha" }
        }
      )
      expect(job.repository.reload.ci_health).to eq("healthy")
      expect(LandingBlockerOverride.overridable?("pr_checks_failing_base_stale")).to be(true)
    end

    # Opting in clears the *checks* gate only. Returning "not blocked" from that
    # branch would have skipped every gate after it -- mergeability, rebase cap,
    # epic siblings, parent, dependencies -- and landed Jobs that are blocked for
    # entirely unrelated reasons.
    it "keeps every other landing gate when opted in" do
      parent = queue_job(issue_number: 9, approved_at: 5.minutes.ago)
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.repository.update!(pr_check_gate: "own_only")
      job.update!(parent_job: parent)
      job.update_columns(
        pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
        pr_checks_failing_names: [ "rspec" ], mergeability_base_sha: "base-sha"
      )
      MainBranchHealth::HealthCheck.create!(
        repository: job.repository, sha: "base-sha", checked_at: Time.current, source: "ci_poll",
        ci_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
      )

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).not_to be_nil
      expect(entry.blocked_reason[:key]).to eq("waiting_to_merge")
    end

    it "does not let the opt-in excuse a failure the job introduced" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.repository.update!(pr_check_gate: "own_only")
      job.update_columns(
        pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
        pr_checks_failing_names: [ "rspec", "mine" ], mergeability_base_sha: "base-sha"
      )
      MainBranchHealth::HealthCheck.create!(
        repository: job.repository, sha: "base-sha", checked_at: Time.current, source: "ci_poll",
        ci_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
      )

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).to eq({ key: "pr_checks_failing", params: { slug: job.slug } })
    end

    it "still blames the job when it fails a check the base passes" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update_columns(
        pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current,
        pr_checks_failing_names: [ "rspec", "mine" ], mergeability_base_sha: "base-sha"
      )
      MainBranchHealth::HealthCheck.create!(
        repository: job.repository, sha: "base-sha", checked_at: Time.current, source: "ci_poll",
        ci_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
      )

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).to eq({ key: "pr_checks_failing", params: { slug: job.slug } })
    end

    it "surfaces no-effective CI repairs instead of the generic failing checks reason" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update_columns(
        pr_checks_sha: "abc123",
        pr_checks_state: "failing",
        pr_checks_checked_at: Time.current,
        landing_failure_reason: "#{PollPullRequestJob::NO_EFFECTIVE_CI_REPAIR_REASON} on abc123"
      )

      expect(described_class.call).to be_nil
      expect(job.reload).to be_approved
      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "ci_repair_no_effective_change", params: { slug: job.slug } })
    end

    it "blocks a job whose PR checks are cached as pending" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update_columns(pr_checks_sha: "abc123", pr_checks_state: "pending", pr_checks_checked_at: Time.current)

      expect(described_class.call).to be_nil
      expect(job.reload).to be_approved
      entry = described_class.entries(Job.where(id: job.id)).first
      expect(entry.blocked_reason).to eq({ key: "pr_checks_pending", params: { slug: job.slug } })
    end

    it "allows landing when PR checks are cached as passing" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update_columns(pr_checks_sha: "abc123", pr_checks_state: "passing", pr_checks_checked_at: Time.current)

      workflow = described_class.call

      expect(workflow.job).to eq(job)
      expect(job.reload).to be_landing
    end

    it "allows landing when pr_checks_state is nil (never polled)" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)

      workflow = described_class.call

      expect(workflow.job).to eq(job)
      expect(job.reload).to be_landing
    end

    it "blocks an Epic member when a sibling has an active ci_failure workflow" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      ready = queue_job(issue_number: 1, approved_at: 2.minutes.ago, epic: epic)
      sibling = queue_job(issue_number: 2, approved_at: 1.minute.ago, epic: epic)
      WorkUnits::Launcher.instantiate(kind: "ci_failure", job: sibling).work_unit.mark_running!

      expect(described_class.call).to be_nil
      expect(ready.reload).to be_approved
      entry = described_class.entries(Job.where(id: ready.id)).first
      expect(entry.blocked_reason).to eq({ key: "ci_failure_in_progress", params: { slug: sibling.slug } })
      expect(entry.waiting_for_jobs.map(&:id)).to eq([sibling.id])
    end

    it "ignores an unowned queued ci_failure workflow on an Epic sibling" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      ready = queue_job(issue_number: 1, approved_at: 2.minutes.ago, epic: epic)
      sibling = queue_job(issue_number: 2, approved_at: 1.minute.ago, epic: epic)
      Workflow.create!(job: sibling, trigger_kind: "ci_failure", state: "queued", agent_provider: sibling.agent_provider)

      workflow = described_class.call

      expect(workflow).to have_attributes(trigger_kind: "merge_train", job: sibling)
      expect([ ready.reload, sibling.reload ]).to all(be_landing)
    end

    it "blocks an Epic member when a sibling's PR checks are failing" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      ready = queue_job(issue_number: 1, approved_at: 2.minutes.ago, epic: epic)
      sibling = queue_job(issue_number: 2, approved_at: 1.minute.ago, epic: epic)
      sibling.update_columns(pr_checks_sha: "abc123", pr_checks_state: "failing", pr_checks_checked_at: Time.current)

      expect(described_class.call).to be_nil
      expect(ready.reload).to be_approved
      entry = described_class.entries(Job.where(id: ready.id)).first
      expect(entry.blocked_reason).to eq({ key: "pr_checks_failing", params: { slug: sibling.slug } })
      expect(entry.waiting_for_jobs.map(&:id)).to eq([sibling.id])
    end

    it "blocks an Epic member when a sibling's PR checks are pending" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      ready = queue_job(issue_number: 1, approved_at: 2.minutes.ago, epic: epic)
      sibling = queue_job(issue_number: 2, approved_at: 1.minute.ago, epic: epic)
      sibling.update_columns(pr_checks_sha: "def456", pr_checks_state: "pending", pr_checks_checked_at: Time.current)

      expect(described_class.call).to be_nil
      expect(ready.reload).to be_approved
      entry = described_class.entries(Job.where(id: ready.id)).first
      expect(entry.blocked_reason).to eq({ key: "pr_checks_pending", params: { slug: sibling.slug } })
    end

    it "prefers failing over pending when an Epic has both kinds of sibling issues" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      ready = queue_job(issue_number: 1, approved_at: 3.minutes.ago, epic: epic)
      failing_sib = queue_job(issue_number: 2, approved_at: 2.minutes.ago, epic: epic)
      pending_sib = queue_job(issue_number: 3, approved_at: 1.minute.ago, epic: epic)
      failing_sib.update_columns(pr_checks_sha: "abc", pr_checks_state: "failing", pr_checks_checked_at: Time.current)
      pending_sib.update_columns(pr_checks_sha: "def", pr_checks_state: "pending", pr_checks_checked_at: Time.current)

      entry = described_class.entries(Job.where(id: ready.id)).first
      expect(entry.blocked_reason).to eq({ key: "pr_checks_failing", params: { slug: failing_sib.slug } })
    end

    it "does not block an Epic member for a sibling that is closed" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      ready = queue_job(issue_number: 1, approved_at: 1.minute.ago, epic: epic)
      closed = Factories.job_record(
        user: user, repository: repository, epic: epic,
        issue_number: 2, pr_number: 2,
        state: "closed", closure_reason: "pr_merged"
      )
      closed.update_columns(pr_checks_sha: "abc", pr_checks_state: "failing", pr_checks_checked_at: Time.current)

      workflow = described_class.call

      expect(workflow.job).to eq(ready)
      expect(ready.reload).to be_landing
    end
  end

  describe ".try_land!" do
    it "enqueues an immediate landing-queue pass when no specific Job is given" do
      expect {
        described_class.try_land!
      }.to have_enqueued_job(LandingQueueProcessorJob)
    end

    it "dispatches an AutoMerge workflow for a specific approved Job" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)

      workflow = described_class.try_land!(job)

      expect(workflow).to be_present
      expect(workflow.trigger_kind).to eq("auto_merge")
      expect(job.reload).to be_landing
    end

    %w[behind dirty].each do |mergeable_state|
      it "defers a known #{mergeable_state} PR to merge-state polling before auto-merge" do
        job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
        job.update!(github_mergeable_state: mergeable_state, mergeability_checked_at: Time.current)
        auto_merge_count = job.workflows.where(trigger_kind: "auto_merge").count

        expect {
          expect(described_class.try_land!(job)).to be_nil
        }.to have_enqueued_job(PollMergeStateJob).with(job.id)

        expect(job.workflows.where(trigger_kind: "auto_merge").count).to eq(auto_merge_count)
        expect(job.reload).to be_approved
      end
    end

    it "refreshes stale mergeability instead of starting auto-merge" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update!(
        github_mergeable_state: "clean",
        mergeability_checked_at: described_class::MERGEABILITY_RECHECK_DELAY.ago - 1.second
      )
      auto_merge_count = job.workflows.where(trigger_kind: "auto_merge").count

      expect {
        expect(described_class.try_land!(job)).to be_nil
      }.to have_enqueued_job(PollMergeStateJob).with(job.id)
      expect(job.workflows.where(trigger_kind: "auto_merge").count).to eq(auto_merge_count)
    end

    it "refreshes unknown mergeability instead of starting auto-merge" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update!(github_mergeable_state: "unknown", mergeability_checked_at: Time.current)
      auto_merge_count = job.workflows.where(trigger_kind: "auto_merge").count

      expect {
        expect(described_class.try_land!(job)).to be_nil
      }.to have_enqueued_job(PollMergeStateJob).with(job.id)
      expect(job.workflows.where(trigger_kind: "auto_merge").count).to eq(auto_merge_count)
    end

    # The inline door used to check only its own Job, so a Job approved while
    # an earlier Job in the same landing slot was already eligible took the
    # slot ahead of it (QueueOrder.tryLand_before_jumps).
    it "lands the front of the queue rather than jumping an earlier eligible Job" do
      older = queue_job(issue_number: 1, approved_at: 10.minutes.ago)
      newer = queue_job(issue_number: 2, approved_at: 1.minute.ago)

      workflow = described_class.try_land!(newer)

      expect(workflow).to have_attributes(job: older, trigger_kind: "auto_merge")
      expect(older.reload).to be_landing
      expect(newer.reload).to be_approved
    end

    it "honours priority over approval time for the inline door too" do
      older = queue_job(issue_number: 1, approved_at: 10.minutes.ago)
      high = queue_job(issue_number: 2, approved_at: 1.minute.ago)
      older.update_columns(priority: "medium")
      high.update_columns(priority: "high")

      workflow = described_class.try_land!(older)

      expect(workflow).to have_attributes(job: high)
      expect(older.reload).to be_approved
    end

    it "still lands its own Job when an earlier Job is blocked" do
      older = queue_job(issue_number: 1, approved_at: 10.minutes.ago)
      older.update!(manual_paused: true)
      newer = queue_job(issue_number: 2, approved_at: 1.minute.ago)

      workflow = described_class.try_land!(newer)

      expect(workflow).to have_attributes(job: newer)
      expect(older.reload).to be_approved
    end

    it "still admits a fresh unstable PR to the existing landing preflight" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.update!(github_mergeable_state: "unstable", mergeability_checked_at: Time.current)

      workflow = described_class.try_land!(job)

      expect(workflow).to have_attributes(job: job, trigger_kind: "auto_merge")
    end

    it "retries a transient landing lock conflict for a specific Job" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      contended = true
      allow(job).to receive(:lock!).and_wrap_original do |lock, *args|
        if contended
          contended = false
          raise ActiveRecord::Deadlocked
        end
        lock.call(*args)
      end

      expect(described_class.try_land!(job)).to have_attributes(job: job, trigger_kind: "auto_merge")
      expect(contended).to be(false)
      expect(job.reload).to be_landing
    end

    it "queues a landing processor retry and requests reconciliation when landing lock conflicts persist" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      allow(job).to receive(:lock!).and_raise(ActiveRecord::Deadlocked)

      expect {
        expect(described_class.try_land!(job)).to be_nil
      }.to have_enqueued_job(LandingQueueProcessorJob)
        .and have_enqueued_job(WorkEngine::ReconcileJob).with(
          hash_including(source: "LandingQueueProcessor.try_land_lock_conflict", job_id: job.id)
        )
    end

    it "no-ops when the Job is not approved" do
      job = Factories.job_record(user: user, repository: repository, issue_number: 1,
                                  pr_number: 1, state: "implemented")

      expect(described_class.try_land!(job)).to be_nil
      expect(job.reload).to be_implemented
    end

    it "no-ops when a blocker (active workflow) is present" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      WorkUnits::Launcher.instantiate(kind: "rebase", job: job).work_unit.mark_running!

      expect(described_class.try_land!(job)).to be_nil
      expect(job.reload).to be_approved
    end

    it "does not let a stale landing Job without active landing work occupy the repository slot" do
      stale_landing = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
      stale_landing.start_landing!
      stale_landing.save!

      target = queue_job(issue_number: 2, approved_at: 1.minute.ago)

      workflow = described_class.try_land!(target)

      expect(workflow).to have_attributes(job: target, trigger_kind: "auto_merge")
      expect(target.reload).to be_landing
      expect(stale_landing.reload).to be_landing
    end

    it "no-ops when the repository landing slot is owned by an active WorkUnit lock" do
      owner = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 1,
        state: "implemented",
        pr_number: 101,
        branch_name: "syrus/issue-1"
      )
      workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: owner)
      workflow.work_unit.update!(state: "running")
      target = queue_job(issue_number: 2, approved_at: 1.minute.ago)

      expect(described_class.try_land!(target)).to be_nil
      expect(target.reload).to be_approved
    end

    it "no-ops when the target Job already has an active landing workflow" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)
      job.start_landing!
      job.save!
      WorkUnits::Launcher.instantiate(kind: "auto_merge", job: job)
      job.update!(state: "approved")

      expect {
        expect(described_class.try_land!(job)).to be_nil
      }.not_to change { Workflow.where(job: job, trigger_kind: "auto_merge").count }

      expect(job.reload).to be_approved
    end

    it "dispatches when another repository is already landing" do
      other_repository = Factories.repository(user: user, auto_merge_enabled: true, name: "other")
      already_landing = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
      already_landing.start_landing!
      already_landing.save!

      target = queue_job(issue_number: 2, approved_at: 1.minute.ago, repository: other_repository)

      workflow = described_class.try_land!(target)

      expect(workflow.job).to eq(target)
      expect(target.reload).to be_landing
    end
  end

  describe "urgent job gate" do
    it "does not block a non-urgent job when no urgent jobs are open" do
      job = queue_job(issue_number: 1, approved_at: 1.minute.ago)

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).to be_blank
    end

    it "blocks a non-urgent job when an urgent job is open in the same repository" do
      queue_job(issue_number: 1, approved_at: 5.minutes.ago).tap { |j| j.update!(priority: "urgent") }
      non_urgent = queue_job(issue_number: 2, approved_at: 4.minutes.ago)

      entry = described_class.entries(Job.where(id: non_urgent.id)).first

      expect(entry.blocked_reason).to eq({ key: "urgent_job_active" })
    end

    it "does not block a non-urgent job when urgent jobs are terminal" do
      Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 1,
        priority: "urgent",
        state: "no_change_needed"
      )
      Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 2,
        priority: "urgent",
        state: "closed"
      )
      non_urgent = queue_job(issue_number: 3, approved_at: 4.minutes.ago)

      entry = described_class.entries(Job.where(id: non_urgent.id)).first

      expect(entry.blocked_reason).to be_blank
    end

    it "does not block a non-urgent job when an urgent job has already failed" do
      Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 1,
        priority: "urgent",
        state: "failed"
      )
      non_urgent = queue_job(issue_number: 2, approved_at: 4.minutes.ago)

      entry = described_class.entries(Job.where(id: non_urgent.id)).first

      expect(entry.blocked_reason).to be_blank
    end

    it "does not block an urgent job even when another urgent job is open" do
      urgent = queue_job(issue_number: 1, approved_at: 1.minute.ago).tap { |j| j.update!(priority: "urgent") }
      queue_job(issue_number: 2, approved_at: 2.minutes.ago).tap { |j| j.update!(priority: "urgent") }

      entry = described_class.entries(Job.where(id: urgent.id)).first

      expect(entry.blocked_reason).to be_blank
    end

    it "does not block transitive prerequisites of an active urgent job" do
      root_prerequisite = queue_job(issue_number: 1, approved_at: 3.minutes.ago)
      direct_prerequisite = queue_job(issue_number: 2, approved_at: 2.minutes.ago)
      urgent = queue_job(issue_number: 3, approved_at: 1.minute.ago).tap { |job| job.update!(priority: "urgent") }
      JobDependency.create!(job: direct_prerequisite, depends_on_job: root_prerequisite, source: "manual")
      JobDependency.create!(job: urgent, depends_on_job: direct_prerequisite, source: "manual")

      entries = described_class.entries(Job.where(id: [ root_prerequisite.id, direct_prerequisite.id, urgent.id ]))
      workflow = described_class.call

      expect(entries.map(&:job_id)).to eq([ root_prerequisite.id, direct_prerequisite.id, urgent.id ])
      expect(entries.first.blocked_reason).to be_blank
      expect(entries.second.blocked_reason).to eq(
        { key: "waiting_to_merge", params: { slug: root_prerequisite.slug } }
      )
      expect(workflow.job).to eq(root_prerequisite)
      expect(root_prerequisite.reload).to be_landing
    end

    it "fetches active urgent jobs for a repository once per entries() call, not once per job" do
      queue_job(issue_number: 1, approved_at: 5.minutes.ago).tap { |j| j.update!(priority: "urgent") }
      non_urgent_a = queue_job(issue_number: 2, approved_at: 4.minutes.ago)
      non_urgent_b = queue_job(issue_number: 3, approved_at: 3.minutes.ago)

      lookups = lambda do |jobs|
        entries = nil
        queries = capture_sql { entries = described_class.entries(Job.where(id: jobs.map(&:id))) }
        expect(entries.map(&:job_id)).to match_array(jobs.map(&:id))
        [ entries, queries.count { |sql| sql.match?(/priority[`"]? =/i) && sql.match?(/state[`"]? IN/i) } ]
      end

      _, single = lookups.call([ non_urgent_a ])
      entries, many = lookups.call([ non_urgent_a, non_urgent_b ])
      expect(many).to eq(single)
      expect(entries.map(&:blocked_reason)).to all(eq({ key: "urgent_job_active" }))
    end

    it "does not let land()'s race-guard re-check use a stale urgent-jobs cache from an earlier entries() snapshot on the same instance" do
      non_urgent = queue_job(issue_number: 1, approved_at: 5.minutes.ago)
      processor = described_class.new

      # Mirrors #call: entries() is computed first (and, with no urgent Jobs
      # yet, memoizes an empty active-urgent-jobs result for this
      # repository), then land() re-validates blockage_for on the same
      # instance later.
      snapshot = processor.entries(Job.where(id: non_urgent.id))
      expect(snapshot.first.blocked_reason).to be_blank

      # Introduce the urgent Job only at the locking read, after the
      # optimistic eligibility check has passed.
      urgent = nil
      allow(non_urgent).to receive(:lock!).and_wrap_original do |lock, *args|
        urgent ||= queue_job(issue_number: 2, approved_at: 1.minute.ago).tap { |job| job.update!(priority: "urgent") }
        lock.call(*args)
      end

      expect { processor.try_land!(non_urgent) }.not_to change { non_urgent.reload.state }
      expect(urgent).to be_persisted
    end

    it "does not let land()'s race-guard re-check use a stale urgent prerequisite closure" do
      root_prerequisite = queue_job(issue_number: 1, approved_at: 3.minutes.ago)
      direct_prerequisite = Factories.job_record(repository: repository, issue_number: 2, state: "running")
      urgent = Factories.job_record(repository: repository, issue_number: 3, state: "running", priority: "urgent")
      removed_dependency = JobDependency.create!(
        job: direct_prerequisite,
        depends_on_job: root_prerequisite,
        source: "manual"
      )
      JobDependency.create!(job: urgent, depends_on_job: direct_prerequisite, source: "manual")
      processor = described_class.new

      snapshot = processor.entries(Job.where(id: root_prerequisite.id))
      expect(snapshot.first.blocked_reason).to be_blank

      dependency_removed = false
      allow(root_prerequisite).to receive(:lock!).and_wrap_original do |lock, *args|
        removed_dependency.destroy!
        # The landing transaction may roll this deletion back after it observes the change.
        dependency_removed = !JobDependency.exists?(removed_dependency.id)
        lock.call(*args)
      end

      expect { processor.try_land!(root_prerequisite) }.not_to change { root_prerequisite.reload.state }
      expect(dependency_removed).to be(true)
    end
  end

  describe "external_pr jobs" do
    def queue_external_pr_job(external_pr_number:, approved_at:, repo: repository)
      Factories.job(
        user: user,
        owner_user: user,
        repository: repo,
        kind: "external_pr",
        issue_number: nil,
        external_pr_number: external_pr_number,
        state: "implemented"
      ).tap do |job|
        job.approve!(via: "operator")
        job.update!(approved_at: approved_at)
      end
    end

    it "does not block an approved external_pr Job that has an external_pr_number" do
      job = queue_external_pr_job(external_pr_number: 7, approved_at: 1.minute.ago)

      entry = described_class.entries(Job.where(id: job.id)).first

      expect(entry.blocked_reason).to be_blank
    end

    it "dispatches ExternalPrMerge (not AutoMerge) for an approved external_pr Job" do
      job = queue_external_pr_job(external_pr_number: 7, approved_at: 1.minute.ago)

      workflow = described_class.call

      expect(workflow).to be_present
      expect(workflow.trigger_kind).to eq("external_pr_merge")
      expect(workflow.job).to eq(job)
      expect(job.reload).to be_landing
    end

    it "dispatches ExternalPrMerge via try_land! for a specific external_pr Job" do
      job = queue_external_pr_job(external_pr_number: 7, approved_at: 1.minute.ago)

      workflow = described_class.try_land!(job)

      expect(workflow).to be_present
      expect(workflow.trigger_kind).to eq("external_pr_merge")
      expect(job.reload).to be_landing
    end

    it "lands both an external_pr Job and a regular Job in different repositories in the same tick" do
      other_repository = Factories.repository(user: user, auto_merge_enabled: true, name: "other")
      regular = queue_job(issue_number: 1, approved_at: 2.minutes.ago)
      external = queue_external_pr_job(external_pr_number: 7, approved_at: 1.minute.ago, repo: other_repository)

      described_class.call

      expect(regular.reload).to be_landing
      expect(external.reload).to be_landing
      expect(Workflow.where(trigger_kind: "auto_merge").pluck(:job_id)).to eq([ regular.id ])
      expect(Workflow.where(trigger_kind: "external_pr_merge").pluck(:job_id)).to eq([ external.id ])
    end
  end

  it "creates the WorkUnitLock with the unsuffixed legacy key for a repository using only the implicit default track" do
    job = queue_job(issue_number: 1, approved_at: 1.minute.ago)

    described_class.call

    unit = WorkUnits::Ownership.active_unit_for_lock_key("landing:repository:#{repository.id}")
    expect(unit).to be_present
    expect(unit.work_unit_locks.pluck(:lock_key)).to include("landing:repository:#{repository.id}")
    expect(job.reload).to be_landing
  end

  describe "delivery-track-aware landing " do
    around do |example|
      @data_root = Pathname.new(Dir.mktmpdir("syrus-data"))
      previous_root = ENV["SYRUS_DATA_ROOT"]
      ENV["SYRUS_DATA_ROOT"] = @data_root.to_s
      example.run
      ENV["SYRUS_DATA_ROOT"] = previous_root
      FileUtils.rm_rf(@data_root)
    end

    def write_bare_clone(repo, syrus_yml:)
      work_dir = Dir.mktmpdir("syrus-work")
      system("git", "init", "-q", "-b", "main", work_dir, exception: true)
      system("git", "-C", work_dir, "config", "user.email", "test@example.com", exception: true)
      system("git", "-C", work_dir, "config", "user.name", "Test", exception: true)
      File.write(File.join(work_dir, ".syrus.yml"), syrus_yml)
      system("git", "-C", work_dir, "add", ".", exception: true)
      system("git", "-C", work_dir, "commit", "-q", "-m", "init", exception: true)

      clone_path = RepositoryBareClone.path_for(repo)
      FileUtils.mkdir_p(clone_path.dirname)
      system("git", "clone", "-q", "--bare", work_dir, clone_path.to_s, exception: true)
      system("git", "--git-dir", clone_path.to_s, "remote", "set-url", "origin", repo.remote_url, exception: true)
    ensure
      FileUtils.rm_rf(work_dir) if work_dir
    end

    describe "track-scoped landing locks" do
      def track_repository
        Factories.repository(user: user, auto_merge_enabled: true, default_branch: "main", name: "trackrepo").tap do |repo|
          write_bare_clone(repo, syrus_yml: <<~YAML)
            delivery:
              tracks:
                default:
                  branch: develop
                hotfix:
                  branch: main
          YAML
        end
      end

      def track_job(repo, issue_number:, approved_at:, delivery_track: nil, pr_number: issue_number)
        Factories.job_record(
          user: user,
          repository: repo,
          issue_number: issue_number,
          pr_number: pr_number,
          delivery_track: delivery_track,
          state: "implemented"
        ).tap do |job|
          job.approve!(via: "github_review")
          job.update!(approved_at: approved_at, github_mergeable_state: "clean", mergeability_checked_at: Time.current)
        end
      end

      it "lands a hotfix-track Job straight to main concurrently with a default-track Job already landing to develop" do
        repo = track_repository
        landing_default = track_job(repo, issue_number: 1, approved_at: 2.minutes.ago, delivery_track: nil)
        landing_default.start_landing!
        landing_default.save!

        hotfix = track_job(repo, issue_number: 2, approved_at: 1.minute.ago, delivery_track: "hotfix")

        workflow = described_class.call

        expect(workflow.job).to eq(hotfix)
        expect(hotfix.reload).to be_landing
        expect(landing_default.reload).to be_landing
      end

      it "serializes two hotfix-track Jobs landing to the same branch" do
        repo = track_repository
        landing_hotfix = track_job(repo, issue_number: 1, approved_at: 2.minutes.ago, delivery_track: "hotfix")
        landing_hotfix.start_landing!
        landing_hotfix.save!
        WorkUnits::Launcher.instantiate(kind: "auto_merge", job: landing_hotfix).work_unit.update!(state: "running")

        other_hotfix = track_job(repo, issue_number: 2, approved_at: 1.minute.ago, delivery_track: "hotfix")

        expect(described_class.call).to be_nil
        expect(other_hotfix.reload).to be_approved
      end

      it "uses the unsuffixed legacy key when a configured track's branch equals the repository default branch" do
        repo = track_repository
        hotfix = track_job(repo, issue_number: 1, approved_at: 1.minute.ago, delivery_track: "hotfix")

        described_class.call

        unit = WorkUnits::Ownership.active_unit_for_lock_key("landing:repository:#{repo.id}")
        expect(unit).to be_present
        expect(unit.work_unit_locks.pluck(:lock_key)).to include("landing:repository:#{repo.id}")
        expect(hotfix.reload).to be_landing
      end

      it "does not let a track-scoped active WorkUnit lock block a different-track try_land!" do
        repo = track_repository
        owner = Factories.job_record(
          user: user,
          repository: repo,
          issue_number: 1,
          state: "implemented",
          pr_number: 101,
          branch_name: "syrus/issue-1",
          delivery_track: nil
        )
        workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: owner)
        workflow.work_unit.update!(state: "running")

        hotfix = track_job(repo, issue_number: 2, approved_at: 1.minute.ago, delivery_track: "hotfix")

        result = described_class.try_land!(hotfix)

        expect(result).to be_present
        expect(hotfix.reload).to be_landing
      end

      it "blocks try_land! for a same-track Job owned by an active WorkUnit lock" do
        repo = track_repository
        owner = Factories.job_record(
          user: user,
          repository: repo,
          issue_number: 1,
          state: "implemented",
          pr_number: 101,
          branch_name: "syrus/issue-1",
          delivery_track: "hotfix"
        )
        workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: owner)
        workflow.work_unit.update!(state: "running")

        other_hotfix = track_job(repo, issue_number: 2, approved_at: 1.minute.ago, delivery_track: "hotfix")

        expect(described_class.try_land!(other_hotfix)).to be_nil
        expect(other_hotfix.reload).to be_approved
      end
    end

    describe "approval: policy gating" do
      let_it_be(:peer) { Factories.user }

      def approval_configured_job(syrus_yml:, owner_user: user)
        write_bare_clone(repository, syrus_yml: syrus_yml)
        Factories.job_record(
          user: user,
          repository: repository,
          owner_user: owner_user,
          issue_number: 1,
          pr_number: 1,
          state: "implemented"
        ).tap do |job|
          job.approve!(via: "operator")
          job.update!(approved_at: 1.minute.ago, github_mergeable_state: "clean", mergeability_checked_at: Time.current)
        end
      end

      it "lands on owner approval alone when only owner approval is required" do
        job = approval_configured_job(syrus_yml: <<~YAML)
          approval:
            job:
              required:
                owner: true
        YAML
        JobApproval.create!(job: job, user: user, approved_at: Time.current)

        workflow = described_class.try_land!(job)

        expect(workflow).to be_present
        expect(job.reload).to be_landing
      end

      it "blocks landing when owner approval is required but missing" do
        job = approval_configured_job(syrus_yml: <<~YAML)
          approval:
            job:
              required:
                owner: true
        YAML

        expect(described_class.try_land!(job)).to be_nil
        expect(job.reload).to be_approved
      end

      it "lands once the owner and an eligible peer have both approved" do
        job = approval_configured_job(syrus_yml: <<~YAML)
          approval:
            job:
              required:
                owner: true
                peer_count: 1
        YAML
        JobApproval.create!(job: job, user: user, approved_at: Time.current)
        JobApproval.create!(job: job, user: peer, approved_at: Time.current)
        RepositoryMembership.create!(repository: repository, user: peer, role: "write")

        workflow = described_class.try_land!(job)

        expect(workflow).to be_present
        expect(job.reload).to be_landing
      end

      it "blocks the recurring queue tick when the required peer approval is missing" do
        job = approval_configured_job(syrus_yml: <<~YAML)
          approval:
            job:
              required:
                owner: true
                peer_count: 1
        YAML
        JobApproval.create!(job: job, user: user, approved_at: Time.current)

        expect(described_class.call).to be_nil
        expect(job.reload).to be_approved
        expect(job.landing_queue_blocked_reason).to eq({ "key" => "approval_not_satisfied" })
        expect(LandingBlockerOverride.overridable?("approval_not_satisfied")).to be(false)
      end

      it "does not count a peer approval from someone without repository access" do
        job = approval_configured_job(syrus_yml: <<~YAML)
          approval:
            job:
              required:
                owner: true
                peer_count: 1
        YAML
        JobApproval.create!(job: job, user: user, approved_at: Time.current)
        JobApproval.create!(job: job, user: peer, approved_at: Time.current)

        expect(described_class.try_land!(job)).to be_nil
        expect(job.reload).to be_approved
      end
    end
  end

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      queries << sql unless payload[:name] == "SCHEMA" || sql.include?("sqlite_master")
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end
