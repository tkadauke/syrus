require "rails_helper"

RSpec.describe WorkUnits::Ownership do
  def attach_work_unit(workflow, member_jobs:, kind: workflow.trigger_kind, state: "running", blocked_reason: nil)
    primary = member_jobs.first
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: primary.repository,
      scope_type: primary.epic_id.present? ? "epic" : "job",
      scope_id: primary.epic_id.presence || primary.id,
      actor: primary.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: kind,
      state: state,
      repository: primary.repository,
      scope_type: intent.scope_type,
      scope_id: intent.scope_id,
      workflow: workflow,
      blocked_reason: blocked_reason
    )
    member_jobs.each_with_index do |job, index|
      unit.work_unit_members.create!(job: job, role: index.zero? ? "primary" : "member")
    end
    unit
  end

  it "ignores active legacy workflows for migrated paths without work units" do
    job = Factories.job_record
    Workflow.create!(job: job, trigger_kind: "initial", state: "running")

    expect(described_class.active_job_ids([ job.id ])).not_to include(job.id)
    expect(described_class.active_trigger_kinds_by_job_id([ job.id ])).to eq({})
  end

  it "ignores replay workflows without WorkUnits" do
    job = Factories.job_record
    Workflow.create!(job: job, trigger_kind: "replay", state: "running")

    expect(described_class.active_job_ids([ job.id ])).not_to include(job.id)
    expect(described_class.active_trigger_kinds_by_job_id([ job.id ])).to eq({})
    expect(described_class.active_trigger_kind_lists_by_job_id([ job.id ])).to eq({})
  end

  it "ignores landing legacy workflow fallbacks after landing moves to work units" do
    job = Factories.job_record
    Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")

    expect(described_class.active_job_ids([ job.id ], kinds: "auto_merge")).not_to include(job.id)
    expect(described_class.active_workflow_ids([ job.id ], kinds: "auto_merge")).to be_empty
  end

  it "derives migrated landing legacy exclusions from WorkDefinition policy" do
    auto_merge = Factories.job_record(issue_number: 421)
    bundle = Factories.job_record(repository: auto_merge.repository, issue_number: 422)
    validation = Factories.job_record(repository: auto_merge.repository, issue_number: 423)
    stack_rebase = Factories.job_record(repository: auto_merge.repository, issue_number: 424)
    manual = Factories.job_record(repository: auto_merge.repository, issue_number: 425)
    Workflow.create!(job: auto_merge, trigger_kind: "auto_merge", state: "running")
    Workflow.create!(job: bundle, trigger_kind: WorkDefinitions.for("job_bundle").workflow_trigger_kind, state: "running")
    Workflow.create!(job: validation, trigger_kind: WorkDefinitions.for("job_bundle_validation").workflow_trigger_kind, state: "running")
    Workflow.create!(job: stack_rebase, trigger_kind: "stack_rebase", state: "running")
    Workflow.create!(job: manual, trigger_kind: "manual", state: "running")

    ids = [ auto_merge.id, bundle.id, validation.id, stack_rebase.id, manual.id ]

    expect(described_class.active_job_ids(ids)).to be_empty
  end

  it "uses work unit membership to report active epic-wide work on member jobs" do
    epic = Factories.epic
    first = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic, issue_number: 101)
    second = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic, issue_number: 102)
    workflow = Workflow.create!(job: first, trigger_kind: "merge_train", state: "running")
    attach_work_unit(workflow, member_jobs: [ first, second ], kind: "merge_train")

    expect(described_class.active_job_ids([ second.id ])).to include(second.id)
    expect(described_class.active_trigger_kinds_by_job_id([ second.id ])).to eq(second.id => "merge_train")
  end

  it "reports every active trigger kind from WorkUnit membership" do
    job = Factories.job_record(issue_number: 151)
    workflow = Workflow.create!(job: job, trigger_kind: "pr_comment", state: "running")
    attach_work_unit(workflow, member_jobs: [ job ], kind: "pr_comment")
    attach_work_unit(nil, member_jobs: [ job ], kind: "ci_failure")
    Workflow.create!(job: job, trigger_kind: "replay", state: "queued")

    result = described_class.active_trigger_kind_lists_by_job_id([ job.id ])

    expect(result.keys).to eq([ job.id ])
    expect(result[job.id]).to contain_exactly("pr_comment", "ci_failure")
  end

  it "reports all active job ids from work unit membership" do
    work_unit_job = Factories.job_record(issue_number: 201)
    legacy_job = Factories.job_record(repository: work_unit_job.repository, issue_number: 202)
    idle_job = Factories.job_record(repository: work_unit_job.repository, issue_number: 203)
    workflow = Workflow.create!(job: work_unit_job, trigger_kind: "manual", state: "succeeded")
    attach_work_unit(workflow, member_jobs: [ work_unit_job ], kind: "manual", state: "blocked")
    Workflow.create!(job: legacy_job, trigger_kind: "replay", state: "queued")

    expect(described_class.all_active_job_ids).to include(work_unit_job.id)
    expect(described_class.all_active_job_ids).not_to include(legacy_job.id, idle_job.id)
  end

  it "reports active workflow ids from work units" do
    work_unit_job = Factories.job_record(issue_number: 211)
    legacy_job = Factories.job_record(repository: work_unit_job.repository, issue_number: 212)
    terminal_workflow = Workflow.create!(
      job: work_unit_job,
      trigger_kind: "manual",
      agent_provider: "codex",
      state: "succeeded"
    )
    legacy_workflow = Workflow.create!(
      job: legacy_job,
      trigger_kind: "replay",
      agent_provider: "codex",
      state: "queued"
    )
    ignored_workflow = Workflow.create!(
      job: work_unit_job,
      trigger_kind: "retry",
      agent_provider: "claude",
      state: "queued"
    )
    attach_work_unit(terminal_workflow, member_jobs: [ work_unit_job ], kind: "manual", state: "running")

    expect(described_class.active_workflow_ids(agent_provider: "codex")).to contain_exactly(terminal_workflow.id)
    expect(described_class.active_workflow_ids([ work_unit_job.id ], kinds: "manual")).to contain_exactly(terminal_workflow.id)
    expect(described_class.active_workflow_ids(agent_provider: "codex")).not_to include(ignored_workflow.id)
    expect(described_class.active_workflow_ids(agent_provider: "codex")).not_to include(legacy_workflow.id)
  end

  it "reports the active workflow for each member job" do
    primary = Factories.job_record(issue_number: 221)
    member = Factories.job_record(repository: primary.repository, user: primary.user, issue_number: 222)
    workflow = Workflow.create!(
      job: primary,
      trigger_kind: "merge_train",
      agent_provider: "codex",
      state: "running"
    )
    attach_work_unit(workflow, member_jobs: [ primary, member ], kind: "merge_train")

    result = described_class.active_workflows_by_job_id([ member.id ], agent_provider: "codex")

    expect(result).to eq(member.id => workflow)
  end

  it "prefers running active units over newer blocked attempts" do
    job = Factories.job_record(issue_number: 225)
    running_workflow = Workflow.create!(job: job, trigger_kind: "ci_failure", state: "running")
    blocked_workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "queued")
    running_unit = attach_work_unit(running_workflow, member_jobs: [ job ], kind: "ci_failure", state: "running")
    blocked_unit = attach_work_unit(blocked_workflow, member_jobs: [ job ], kind: "rebase", state: "blocked")
    blocked_unit.update!(created_at: 5.minutes.from_now)

    expect(described_class.active_units_by_job_id([ job.id ])).to eq(job.id => running_unit)
    expect(described_class.active_workflows_by_job_id([ job.id ])).to eq(job.id => running_workflow)
    expect(described_class.active_trigger_kinds_by_job_id([ job.id ])).to eq(job.id => "ci_failure")
  end

  it "builds dashboard ownership facts from one active membership snapshot" do
    running = Factories.job_record(issue_number: 226)
    blocked = Factories.job_record(repository: running.repository, issue_number: 227)
    landing = Factories.job_record(repository: running.repository, issue_number: 228)
    running_workflow = Workflow.create!(job: running, trigger_kind: "ci_failure", state: "running")
    blocked_workflow = Workflow.create!(job: blocked, trigger_kind: "manual_visual_review", state: "running")
    landing_workflow = Workflow.create!(job: landing, trigger_kind: "auto_merge", state: "running")
    running_unit = attach_work_unit(running_workflow, member_jobs: [ running ], kind: "ci_failure", state: "running")
    blocked_unit = attach_work_unit(blocked_workflow, member_jobs: [ blocked ], kind: "manual_visual_review", state: "blocked", blocked_reason: "admission_control")
    attach_work_unit(landing_workflow, member_jobs: [ landing ], kind: "auto_merge", state: "blocked", blocked_reason: "admission_control")

    snapshot = described_class.snapshot_for_job_ids([ running.id, blocked.id, landing.id ])

    expect(snapshot.runnable_job_ids).to contain_exactly(running.id)
    expect(snapshot.running_job_ids).to contain_exactly(running.id)
    expect(snapshot.running_workflows_by_job_id).to eq(running.id => running_workflow)
    expect(snapshot.blocked_job_ids).to contain_exactly(blocked.id)
    expect(snapshot.blocked_job_ids(include_landing: true)).to contain_exactly(blocked.id, landing.id)
    expect(snapshot.blocked_job_ids(reasons: WorkUnit::PAUSE_BLOCKED_REASONS)).to be_empty
    expect(snapshot.active_trigger_kinds_by_job_id).to eq(
      running.id => "ci_failure",
      blocked.id => "manual_visual_review",
      landing.id => "auto_merge"
    )
    active_repair = snapshot.active_repair_work_by_job_id.fetch(running.id)
    expect(active_repair.kind).to eq("ci_failure")
    expect(active_repair.workflow).to eq(running_workflow)
    expect(active_repair.work_unit).to eq(running_unit)
    expect(snapshot.active_repair_work_by_job_id).not_to have_key(blocked.id)
    active_landing = snapshot.active_landing_work_by_job_id.fetch(landing.id)
    expect(active_landing.kind).to eq("auto_merge")
    expect(active_landing.workflow).to eq(landing_workflow)
    expect(blocked_unit.blocked_reason).to eq("admission_control")
  end

  it "does not fall back to migrated legacy workflows when no active work unit owns the job" do
    job = Factories.job_record(issue_number: 223)
    Workflow.create!(
      job: job,
      trigger_kind: "initial",
      agent_provider: "claude",
      state: "queued"
    )

    expect(described_class.active_workflows_by_job_id([ job.id ], agent_provider: "claude")).to eq({})
    expect(described_class.active_workflows_by_job_id([ job.id ], agent_provider: "codex")).to eq({})
  end

  it "filters active membership by work unit kind" do
    job = Factories.job
    retry_workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "running")
    feedback = Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "running")
    attach_work_unit(retry_workflow, member_jobs: [ job ], kind: "retry")
    attach_work_unit(feedback, member_jobs: [ job ], kind: "chat_feedback")

    expect(described_class.active_for_job_kind?(job, "retry")).to be true
    expect(described_class.active_for_job_kind?(job, "merge_train")).to be false
    expect(described_class.active_units_by_job_id([ job.id ], kinds: "chat_feedback")[job.id].workflow).to eq(feedback)
  end

  it "reports active epic scoped units" do
    epic = Factories.epic
    job = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic, issue_number: 101)
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train", state: "running")
    attach_work_unit(workflow, member_jobs: [ job ], kind: "merge_train")

    expect(described_class.active_for_epic?(epic, kinds: "merge_train")).to be true
    expect(described_class.active_for_epic?(epic, kinds: "retry")).to be false
  end

  it "reports active epic units through member jobs even when the unit scope is job-shaped" do
    epic = Factories.epic
    first = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic, issue_number: 102)
    second = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic, issue_number: 103)
    workflow = Workflow.create!(job: first, trigger_kind: "merge_train", state: "running")
    unit = attach_work_unit(workflow, member_jobs: [ first, second ], kind: "merge_train")
    unit.update!(scope_type: "job", scope_id: first.id)

    expect(described_class.active_units_for_epic(epic, kinds: "merge_train")).to contain_exactly(unit)
    expect(described_class.active_for_epic?(epic, kinds: "merge_train")).to be true
  end

  it "reports active units by persisted lock key" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
    unit = attach_work_unit(workflow, member_jobs: [ job ], kind: "auto_merge")
    unit.work_unit_locks.create!(lock_key: "landing:repository:#{job.repository_id}")

    expect(described_class.active_for_lock_key?("landing:repository:#{job.repository_id}")).to be true
    expect(described_class.active_unit_for_lock_key("landing:repository:#{job.repository_id}")).to eq(unit)
  end

  # Regression: sorting whole work_units rows pulled blocked_details through
  # MySQL's sort buffer, and a large one failed the lookup with "Out of sort
  # memory". The ordered query selects ids only.
  it "never sorts whole WorkUnit rows to find a lock owner" do
    job = Factories.job_record(issue_number: 297)
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    unit = attach_work_unit(workflow, member_jobs: [ job ], kind: "initial")
    unit.work_unit_locks.create!(lock_key: "job:#{job.id}")
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/ORDER BY/i) }

    owners = nil
    owner = nil
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      owner = described_class.active_unit_for_lock_key("job:#{job.id}")
      owners = described_class.active_units_for_lock_keys([ "job:#{job.id}" ])
    end

    expect(owner).to eq(unit)
    expect(owners).to eq("job:#{job.id}" => unit)
    expect(queries).not_to be_empty
    expect(queries.grep(/SELECT\s+"work_units"\.\*/i)).to be_empty
  end

  it "reports active units for persisted lock keys in one batch" do
    first_job = Factories.job_record(issue_number: 298)
    second_job = Factories.job_record(repository: first_job.repository, issue_number: 299)
    first_workflow = Workflow.create!(job: first_job, trigger_kind: "initial", state: "running")
    second_workflow = Workflow.create!(job: second_job, trigger_kind: "initial", state: "running")
    first_unit = attach_work_unit(first_workflow, member_jobs: [ first_job ], kind: "initial")
    second_unit = attach_work_unit(second_workflow, member_jobs: [ second_job ], kind: "initial")
    first_unit.work_unit_locks.create!(lock_key: "job:#{first_job.id}")
    second_unit.work_unit_locks.create!(lock_key: "job:#{second_job.id}")

    owners = described_class.active_units_for_lock_keys(
      [ "job:#{second_job.id}", "missing", "job:#{first_job.id}" ]
    )

    expect(owners).to eq(
      "job:#{first_job.id}" => first_unit,
      "job:#{second_job.id}" => second_unit
    )
    expect(owners.values.map(&:workflow)).to contain_exactly(first_workflow, second_workflow)
  end

  it "reports blocked job ids while excluding landing units by default" do
    blocked = Factories.job_record(issue_number: 301)
    landing = Factories.job_record(repository: blocked.repository, issue_number: 302)
    blocked_workflow = Workflow.create!(job: blocked, trigger_kind: "initial", state: "running")
    landing_workflow = Workflow.create!(job: landing, trigger_kind: "auto_merge", state: "running")
    attach_work_unit(blocked_workflow, member_jobs: [ blocked ], kind: "initial", state: "blocked")
    attach_work_unit(landing_workflow, member_jobs: [ landing ], kind: "auto_merge", state: "blocked")

    expect(described_class.all_blocked_job_ids).to include(blocked.id)
    expect(described_class.all_blocked_job_ids).not_to include(landing.id)
    expect(described_class.all_blocked_job_ids(include_landing: true)).to include(blocked.id, landing.id)
  end

  it "filters blocked job ids by blocked_reason when reasons: is given" do
    manually_paused = Factories.job_record(issue_number: 304)
    dependency_blocked = Factories.job_record(repository: manually_paused.repository, issue_number: 305)
    manual_pause_workflow = Workflow.create!(job: manually_paused, trigger_kind: "initial", state: "running")
    dependency_workflow = Workflow.create!(job: dependency_blocked, trigger_kind: "initial", state: "running")
    attach_work_unit(manual_pause_workflow, member_jobs: [ manually_paused ], kind: "initial", state: "blocked", blocked_reason: "manual_pause")
    attach_work_unit(dependency_workflow, member_jobs: [ dependency_blocked ], kind: "initial", state: "blocked", blocked_reason: "stack_dependencies_not_ready")

    scoped = described_class.all_blocked_job_ids(reasons: WorkUnit::PAUSE_BLOCKED_REASONS)

    expect(scoped).to include(manually_paused.id)
    expect(scoped).not_to include(dependency_blocked.id)
    expect(described_class.all_blocked_job_ids).to include(manually_paused.id, dependency_blocked.id)
  end

  it "filters blocked_job_ids/blocked_for_job? by blocked_reason when reasons: is given" do
    admission_blocked = Factories.job_record(issue_number: 310)
    provider_blocked = Factories.job_record(repository: admission_blocked.repository, issue_number: 311)
    admission_workflow = Workflow.create!(job: admission_blocked, trigger_kind: "initial", state: "running")
    provider_workflow = Workflow.create!(job: provider_blocked, trigger_kind: "initial", state: "running")
    attach_work_unit(admission_workflow, member_jobs: [ admission_blocked ], kind: "initial", state: "blocked", blocked_reason: "admission_control")
    attach_work_unit(provider_workflow, member_jobs: [ provider_blocked ], kind: "initial", state: "blocked", blocked_reason: "provider_availability")

    scoped = described_class.blocked_job_ids([ admission_blocked.id, provider_blocked.id ], reasons: WorkUnit::PAUSE_BLOCKED_REASONS)

    expect(scoped).to include(provider_blocked.id)
    expect(scoped).not_to include(admission_blocked.id)
    expect(described_class.blocked_for_job?(admission_blocked, reasons: WorkUnit::PAUSE_BLOCKED_REASONS)).to be false
    expect(described_class.blocked_for_job?(provider_blocked, reasons: WorkUnit::PAUSE_BLOCKED_REASONS)).to be true
    expect(described_class.blocked_for_job?(admission_blocked)).to be true
  end

  it "counts blocked jobs from an Active Record scope without materializing ids" do
    queued_blocked = Factories.job_record(issue_number: 306, state: "queued")
    running_blocked = Factories.job_record(repository: queued_blocked.repository, issue_number: 307, state: "running")
    queued_unblocked = Factories.job_record(repository: queued_blocked.repository, issue_number: 308, state: "queued")
    landing_blocked = Factories.job_record(repository: queued_blocked.repository, issue_number: 309, state: "queued")
    attach_work_unit(
      Workflow.create!(job: queued_blocked, trigger_kind: "initial", state: "running"),
      member_jobs: [ queued_blocked ],
      kind: "initial",
      state: "blocked"
    )
    attach_work_unit(
      Workflow.create!(job: running_blocked, trigger_kind: "initial", state: "running"),
      member_jobs: [ running_blocked ],
      kind: "initial",
      state: "blocked"
    )
    attach_work_unit(
      Workflow.create!(job: queued_unblocked, trigger_kind: "initial", state: "running"),
      member_jobs: [ queued_unblocked ],
      kind: "initial",
      state: "running"
    )
    attach_work_unit(
      Workflow.create!(job: landing_blocked, trigger_kind: "auto_merge", state: "running"),
      member_jobs: [ landing_blocked ],
      kind: "auto_merge",
      state: "blocked"
    )

    queued_scope = Job.where(id: [ queued_blocked.id, running_blocked.id, queued_unblocked.id, landing_blocked.id ], state: "queued").select(:id)

    expect(described_class.blocked_job_count(queued_scope)).to eq(1)
    expect(described_class.blocked_job_count(queued_scope, include_landing: true)).to eq(2)
  end

  it "returns blocked metadata keyed by job id" do
    job = Factories.job_record(issue_number: 303)
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    unit = attach_work_unit(workflow, member_jobs: [ job ], kind: "initial", state: "blocked")
    blocked_until = 10.minutes.from_now
    unit.update!(
      blocked_reason: "admission_control",
      blocked_until: blocked_until,
      blocked_details: { "reason" => "worker_host_pressure_high" }
    )

    data = described_class.blocked_data_by_job_id([ job.id ]).fetch(job.id)

    expect(data).to include(
      reason: "admission_control",
      next_check_at: blocked_until.iso8601,
      count: nil,
      details: { "reason" => "worker_host_pressure_high" }
    )
    expect(data.fetch(:at)).to be_present
  end

  it "filters active lock ownership by kind" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
    unit = attach_work_unit(workflow, member_jobs: [ job ], kind: "auto_merge")
    unit.work_unit_locks.create!(lock_key: "job:#{job.id}")

    expect(described_class.active_for_lock_key?("job:#{job.id}", kinds: "auto_merge")).to be true
    expect(described_class.active_for_lock_key?("job:#{job.id}", kinds: "merge_train")).to be false
  end

  it "reports active work units whose definitions block CI repair" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
    unit = attach_work_unit(workflow, member_jobs: [ job ], kind: "auto_merge")

    expect(described_class.active_ci_failure_blocking_unit_for_job(job)).to eq(unit)
    expect(described_class.ci_failure_blocked_for_job?(job)).to be true
  end

  it "does not treat ordinary job work as a CI repair blocker" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "running")
    attach_work_unit(workflow, member_jobs: [ job ], kind: "retry")

    expect(described_class.active_ci_failure_blocking_unit_for_job(job)).to be_nil
    expect(described_class.ci_failure_blocked_for_job?(job)).to be false
  end

  it "blocks CI repair for epic-wide units on member jobs" do
    epic = Factories.epic
    first = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic, issue_number: 101)
    second = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic, issue_number: 102)
    workflow = Workflow.create!(job: first, trigger_kind: "merge_train", state: "running")
    unit = attach_work_unit(workflow, member_jobs: [ first, second ], kind: "merge_train")

    expect(described_class.active_ci_failure_blocking_unit_for_job(second)).to eq(unit)
    expect(described_class.ci_failure_blocked_for_job?(second)).to be true
  end

  it "ignores released locks and terminal units" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
    unit = attach_work_unit(workflow, member_jobs: [ job ], kind: "auto_merge")
    lock = unit.work_unit_locks.create!(lock_key: "job:#{job.id}")

    expect(described_class.active_for_lock_key?("job:#{job.id}")).to be true

    lock.release!
    expect(described_class.active_for_lock_key?("job:#{job.id}")).to be false

    unit.work_unit_locks.create!(lock_key: "job:#{job.id}")
    unit.mark_terminal!("cancelled")
    expect(described_class.active_for_lock_key?("job:#{job.id}")).to be false
  end

  it "prefers work unit ownership over stale direct workflow fallback" do
    job = Factories.job
    legacy = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    active = Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "running")
    attach_work_unit(active, member_jobs: [ job ], kind: "chat_feedback")
    legacy.update!(created_at: 1.minute.from_now)

    expect(described_class.active_trigger_kinds_by_job_id([ job.id ])).to eq(job.id => "chat_feedback")
  end
end
