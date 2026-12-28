class WorkUnitMember < ApplicationRecord
  ROLES = %w[primary member dependency repair_target exported_job].freeze

  belongs_to :work_unit, touch: true
  belongs_to :job

  after_create_commit -> { broadcast_affecting_workflow_change("created") }
  after_update_commit -> { broadcast_affecting_workflow_change("updated") }
  after_destroy_commit -> { broadcast_affecting_workflow_change("destroyed") }

  validates :role, presence: true, inclusion: { in: ROLES }
  validates :job_id, uniqueness: { scope: [ :work_unit_id, :role ] }

  private

  def broadcast_affecting_workflow_change(action)
    AppEvents.broadcast_job_resource(
      job_id:,
      type: "job.updated",
      resource: "job",
      id: job_id,
      changed: [ "workflow.membership_#{action}" ]
    )
  end
end
