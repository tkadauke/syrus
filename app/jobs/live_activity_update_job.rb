class LiveActivityUpdateJob < ApplicationJob
  queue_as :default

  def perform(job_id)
    LiveActivity.active.where(job_id: job_id).includes(:job, :mobile_device).find_each do |activity|
      LiveActivities::Delivery.new.call(activity)
    end
  end
end
