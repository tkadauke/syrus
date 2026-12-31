require "rails_helper"

# Regression: non-transactional specs that cleaned up by destroying their User
# left each launched Workflow's WorkUnit (with its intent, members and active
# locks) behind in the shared test database, and the Lean oracle specs, which
# export every row, then failed with "world is not valid for the kernel".
RSpec.describe WorkEngineOrphanCleanup do
  def launched_job
    job = Factories.job
    expect(job.workflows.first.work_unit).to be_present
    job
  end

  it "deletes the work-engine records a destroyed Job's Workflow leaves behind" do
    kept = launched_job
    gone = launched_job
    unit = gone.workflows.first.work_unit
    intent = unit.work_intent
    WorkUnitMember.create!(work_unit: unit, job: gone) unless unit.work_unit_members.exists?
    WorkUnitLock.create!(work_unit: unit, lock_key: "orphan-cleanup-spec:#{unit.id}", acquired_at: Time.current) unless unit.work_unit_locks.exists?

    complete_memory_offboarding!(gone.user)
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
    complete_memory_offboarding!(launched_job.user)
    expect(LeanOracle.dangling_references(WorkEngine::CanonicalWorld.export)).to include(match(/\Aunit \d+ -> workflow \d+\z/))

    described_class.delete_orphans!

    expect(LeanOracle.dangling_references(WorkEngine::CanonicalWorld.export)).to be_empty
  end
end
