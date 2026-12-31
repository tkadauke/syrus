require "rails_helper"

# Regression: non-transactional specs that clean up with `delete_all` leave a
# launched Workflow's WorkUnit (with its intent, members and active locks)
# behind in the shared test database, and the Lean oracle specs, which export
# every row, then fail with "world is not valid for the kernel". (A real
# destroy removes them; see spec/models/work_engine_record_removal_spec.rb.)
RSpec.describe WorkEngineOrphanCleanup do
  def launched_job
    job = Factories.job
    expect(job.workflows.first.work_unit).to be_present
    job
  end

  # What a `delete_all` cleanup does: the rows go, their callbacks never run.
  def delete_without_callbacks(job)
    Step.where(workflow_id: job.workflows.select(:id)).delete_all
    Workflow.where(job_id: job.id).delete_all
    Job.where(id: job.id).delete_all
  end

  it "deletes the work-engine records a destroyed Job's Workflow leaves behind" do
    kept = launched_job
    gone = launched_job
    unit = gone.workflows.first.work_unit
    intent = unit.work_intent
    WorkUnitMember.create!(work_unit: unit, job: gone) unless unit.work_unit_members.exists?
    WorkUnitLock.create!(work_unit: unit, lock_key: "orphan-cleanup-spec:#{unit.id}", acquired_at: Time.current) unless unit.work_unit_locks.exists?

    delete_without_callbacks(gone)
    expect(WorkUnit.where(id: unit.id)).to exist

    described_class.delete_orphans!

    expect(WorkUnit.where(id: unit.id)).not_to exist
    expect(WorkIntent.where(id: intent.id)).not_to exist
    expect(WorkUnitMember.where(work_unit_id: unit.id)).not_to exist
    expect(WorkUnitLock.where(work_unit_id: unit.id)).not_to exist
    expect(kept.workflows.first.reload.work_unit).to be_present
  end

  it "leaves a world the kernel's validity check accepts" do
    launched_job
    delete_without_callbacks(launched_job)
    expect(LeanOracle.dangling_references(WorkEngine::CanonicalWorld.export)).to include(match(/\Aunit \d+ -> workflow \d+\z/))

    described_class.delete_orphans!

    expect(LeanOracle.dangling_references(WorkEngine::CanonicalWorld.export)).to be_empty
  end
end
