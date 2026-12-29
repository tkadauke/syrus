class BreakGlassEffect < ApplicationRecord
  belongs_to :run
  belongs_to :operator, class_name: "User"
  belongs_to :subject, polymorphic: true

  validates :tool, :inverse, presence: true

  def self.operator_for(run)
    intervention = RecoveryIntervention.find_by!(job_id: run.job_id, resulting_workflow_id: run.workflow_id, action: "break_glass")
    User.find(intervention.actor_id)
  end

  def self.record!(run:, subject:, tool:, before:, inverse:)
    operator = operator_for(run)
    transaction(requires_new: true) do
      StateTransition.with_source("operator", user: operator, metadata: { break_glass_run: run.id }) do
        after = yield
        create!(run:, operator:, subject:, tool:, before_value: before, after_value: after, inverse:)
      end
    end
  end
end
