class ChatWakeupSweepJob < ApplicationJob
  queue_as :control_plane

  def perform(now: Time.current)
    ChatWakeup.pending.where(fire_at: ..now).find_each do |wakeup|
      next if wakeup.fire_retry_outstanding?(now:)

      ChatWakeupFireJob.perform_later(wakeup.id)
    end
  end
end
