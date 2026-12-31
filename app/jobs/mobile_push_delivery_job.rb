class MobilePushDeliveryJob < ApplicationJob
  queue_as :control_plane

  discard_on ActiveRecord::RecordNotFound

  def perform(notification_id, scope = {})
    notification = Notification.find(notification_id)
    return unless notification.deliverable_for?(scope, channel: :push)

    MobileDevices::PushDelivery.new(notification).call
  end
end
