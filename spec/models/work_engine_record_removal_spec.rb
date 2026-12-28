require "rails_helper"

# WorkUnits, their locks and members, and WorkIntents carry no foreign keys.
# Destroying a User or Repository cascades through Jobs to Workflows; without
# the work-engine side of that cascade each launched Workflow's unit stayed
# behind naming a missing Workflow, still holding its active locks, and the
# Lean kernel's World.Valid (referential integrity) no longer held.
RSpec.describe "Work engine records when their owners are destroyed" do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository) }

  def dangling_references
    {
      units_naming_missing_workflow: WorkUnit.where.not(workflow_id: nil).where.not(workflow_id: Workflow.select(:id)).count,
      units_naming_missing_intent: WorkUnit.where.not(work_intent_id: WorkIntent.select(:id)).count,
      units_naming_missing_parent: WorkUnit.where.not(parent_work_unit_id: nil).where.not(parent_work_unit_id: WorkUnit.select(:id)).count,
      units_naming_missing_preemptor: WorkUnit.where.not(preempted_by_work_unit_id: nil).where.not(preempted_by_work_unit_id: WorkUnit.select(:id)).count,
      units_scoped_to_missing_job: WorkUnit.where(scope_type: "job").where.not(scope_id: Job.select(:id)).count,
      locks_naming_missing_unit: WorkUnitLock.where.not(work_unit_id: WorkUnit.select(:id)).count,
      members_naming_missing_unit: WorkUnitMember.where.not(work_unit_id: WorkUnit.select(:id)).count,
      members_naming_missing_job: WorkUnitMember.where.not(job_id: Job.select(:id)).count,
      intents_scoped_to_missing_job: WorkIntent.where(scope_type: "job").where.not(scope_id: Job.select(:id)).count,
      intents_superseded_by_missing_intent: WorkIntent.where.not(superseded_by_work_intent_id: nil)
        .where.not(superseded_by_work_intent_id: WorkIntent.select(:id)).count
    }
  end

  def expect_referential_integrity
    references = dangling_references
    expect(references).to eq(references.transform_values { 0 })
  end

  it "leaves nothing behind when a User with a launched Job is destroyed" do
    workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job)
    workflow.start!
    unit = workflow.work_unit
    expect(unit.work_unit_locks.active.pluck(:lock_key)).to eq([ "job:#{job.id}" ])

    complete_memory_offboarding!(user)

    expect(WorkUnit.where(id: unit.id)).not_to exist
    expect(WorkIntent.where(id: unit.work_intent_id)).not_to exist
    expect(WorkUnitLock.active.where(lock_key: "job:#{job.id}")).not_to exist
    expect_referential_integrity
  end

  it "leaves nothing behind when a Repository with a launched Job is destroyed" do
    workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job)

    repository.destroy!

    expect(WorkUnit.where(workflow_id: workflow.id)).not_to exist
    expect_referential_integrity
  end

  it "keeps another User's work while removing the destroyed User's" do
    other_job = Factories.job_record(issue_number: 4242)
    other_workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: other_job)
    WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job)

    complete_memory_offboarding!(user)

    expect(other_workflow.work_unit.reload.work_unit_locks.active.pluck(:lock_key)).to eq([ "job:#{other_job.id}" ])
    expect(other_workflow.work_unit.work_intent.reload).to be_present
    expect_referential_integrity
  end

  it "removes a destroyed Job's membership in another Job's unit and keeps that unit" do
    other_job = Factories.job_record(issue_number: 4243)
    other_workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: other_job)
    other_unit = other_workflow.work_unit
    other_unit.work_unit_members.create!(job: job, role: "member")

    job.destroy!

    expect(other_unit.reload.work_unit_members.pluck(:job_id)).to eq([ other_job.id ])
    expect_referential_integrity
  end

  it "keeps an intent another Job's unit still carries" do
    other_job = Factories.job_record(issue_number: 4244)
    workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job)
    other_workflow = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: other_job)
    shared_intent = other_workflow.work_unit.work_intent
    workflow.work_unit.update!(work_intent: shared_intent)

    job.destroy!

    expect(shared_intent.reload.work_units).to contain_exactly(other_workflow.work_unit)
    expect_referential_integrity
  end

  it "removes a workflow-less unit and pending intent scoped to the destroyed Job" do
    intent = WorkIntent.create!(kind: "initial", state: "requested", repository: repository,
                                scope_type: "job", scope_id: job.id, actor: user, source_type: "spec")
    unit = WorkUnit.create!(work_intent: intent, kind: "initial", state: "blocked", blocked_reason: "admission_control",
                            repository: repository, scope_type: "job", scope_id: job.id)
    unit.work_unit_members.create!(job: job, role: "primary")
    unit.work_unit_locks.create!(lock_key: "job:#{job.id}")
    unlaunched_intent = WorkIntent.create!(kind: "initial", state: "requested", repository: repository,
                                           scope_type: "job", scope_id: job.id, actor: user, source_type: "spec")

    job.destroy!

    expect(WorkUnit.where(id: unit.id)).not_to exist
    expect(WorkIntent.where(id: [ intent.id, unlaunched_intent.id ])).not_to exist
    expect_referential_integrity
  end

  it "keeps a workflow-less unit another Job is still a member of" do
    other_job = Factories.job_record(issue_number: 4245)
    intent = WorkIntent.create!(kind: "initial", state: "requested", repository: repository,
                                scope_type: "job", scope_id: other_job.id, actor: user, source_type: "spec")
    unit = WorkUnit.create!(work_intent: intent, kind: "initial", state: "queued",
                            repository: repository, scope_type: "job", scope_id: other_job.id)
    unit.work_unit_members.create!(job: other_job, role: "primary")
    unit.work_unit_members.create!(job: job, role: "member")

    job.destroy!

    expect(unit.reload.work_unit_members.pluck(:job_id)).to eq([ other_job.id ])
    expect_referential_integrity
  end

  it "detaches and cancels an active child of a destroyed unit" do
    other_job = Factories.job_record(issue_number: 4246)
    parent = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job).work_unit
    child_intent = WorkIntent.create!(kind: "landing_validation", state: "requested", repository: other_job.repository,
                                      scope_type: "job", scope_id: other_job.id, actor: other_job.user, source_type: "spec")
    child_workflow = Workflow.create!(job: other_job, trigger_kind: "landing_validation", state: "running")
    child = WorkUnit.create!(work_intent: child_intent, kind: "landing_validation", state: "running",
                             repository: other_job.repository, scope_type: "job", scope_id: other_job.id,
                             workflow: child_workflow, parent_work_unit: parent)
    finished_child = WorkUnit.create!(work_intent: child_intent, kind: "landing_validation", state: "succeeded",
                                      repository: other_job.repository, scope_type: "job", scope_id: other_job.id,
                                      parent_work_unit: parent, preempted_by_work_unit: parent)

    job.destroy!

    expect(child.reload).to have_attributes(parent_work_unit_id: nil, state: "cancelled")
    expect(child_workflow.reload).to be_cancelled
    expect(finished_child.reload).to have_attributes(parent_work_unit_id: nil, preempted_by_work_unit_id: nil, state: "succeeded")
    expect_referential_integrity
  end
end
