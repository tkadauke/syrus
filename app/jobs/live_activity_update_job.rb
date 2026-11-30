class LiveActivityUpdateJob < ApplicationJob
  def perform(job_id)
    LiveActivity.active.where(job_id: job_id).includes(:job, :mobile_device, :user).find_each do |activity|
      # Registration checked that the user could see the Job and owned an
      # active device; an activity lives for hours after that. A user who has
      # since lost access, or a signed-out device, must not keep receiving the
      # Job's state (F181).
      next activity.end! unless still_deliverable?(activity)

      LiveActivities::Delivery.new.call(activity)
    end
  end

  private

  def still_deliverable?(activity)
    device = activity.mobile_device
    return false unless device && device.disabled_at.nil? && device.user_id == activity.user_id

    Pundit.policy_scope!(activity.user, Job).where(id: activity.job_id).exists?
  end
end
