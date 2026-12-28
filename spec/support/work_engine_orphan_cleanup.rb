# Non-transactional examples (`self.use_transactional_tests = false`) clean up
# by destroying their Users or Repositories, which cascades to Jobs and
# Workflows. WorkUnits have neither a `dependent:` option nor a foreign key, so
# that cascade leaves each launched Workflow's WorkUnit behind -- with its
# members, active locks and WorkIntent -- pointing at a Workflow that no longer
# exists. The rows outlive the run in the shared test database, and any later
# spec that reads the whole work engine sees them: the Lean oracle specs export
# every row, and the kernel rightly rejects a unit that names a missing
# Workflow as an invalid world.
#
# This hook runs after each non-transactional example's own cleanup (config
# hooks are the outermost `after`) and deletes exactly the work-engine records
# that cleanup orphaned.
module WorkEngineOrphanCleanup
  module_function

  def delete_orphans!
    member_of_missing_job = WorkUnitMember.where.not(job_id: Job.select(:id))
    orphaned_unit_ids = WorkUnit.where.not(workflow_id: nil).where.not(workflow_id: Workflow.select(:id)).pluck(:id)
    orphaned_unit_ids |= WorkUnit.where(workflow_id: nil, id: member_of_missing_job.select(:work_unit_id))
      .where.not(id: WorkUnitMember.where(job_id: Job.select(:id)).select(:work_unit_id)).pluck(:id)
    intent_ids = WorkUnit.where(id: orphaned_unit_ids).distinct.pluck(:work_intent_id)

    member_of_missing_job.delete_all
    return if orphaned_unit_ids.empty?

    WorkUnitMember.where(work_unit_id: orphaned_unit_ids).delete_all
    WorkUnitLock.where(work_unit_id: orphaned_unit_ids).delete_all
    WorkUnit.where(parent_work_unit_id: orphaned_unit_ids).update_all(parent_work_unit_id: nil)
    WorkUnit.where(preempted_by_work_unit_id: orphaned_unit_ids).update_all(preempted_by_work_unit_id: nil)
    WorkUnit.where(id: orphaned_unit_ids).delete_all
    WorkIntent.where(superseded_by_work_intent_id: intent_ids).update_all(superseded_by_work_intent_id: nil)
    WorkIntent.where(id: intent_ids).where.not(id: WorkUnit.select(:work_intent_id)).delete_all
  end
end

RSpec.configure do |config|
  config.after do
    next unless self.class.respond_to?(:use_transactional_tests)

    WorkEngineOrphanCleanup.delete_orphans! unless self.class.use_transactional_tests
  end
end
