class LiveActivityUpdateJob < ApplicationJob
  queue_as :control_plane

  def perform(job_id)
    LiveActivity.active.where(job_id: job_id).find_each { |activity| LiveActivities::Delivery.new(activity).call }
  end
end
