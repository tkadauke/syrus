module PendingActions
  class HoldJobRelaunches < Base
    action_key "hold_job_relaunches"
    availability_operation :hold
    repairs_job!

    def execute
      Repairs::JobOperation.call(job: accessible_action_job, operation: "hold", user:, origin: "tool")
    end

    def validate_payload(errors)
      errors.add(:payload, "job_id is required") if payload["job_id"].blank?
      errors.add(:reason, "is required") if reason.blank?
    end

    def presentation_label = I18n.t("repairs.hold.label", job: presentation_job_slug)
    def presentation_detail = I18n.t("repairs.hold.detail")

    private

    def repair_action_job_or_nil
      scope = user.admin? ? Job.visible_to(user, scope: Job.all) : Job.visible_to(user)
      scope.find_by(id: payload["job_id"])
    end
  end
end
