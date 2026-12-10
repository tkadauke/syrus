class ChatLoopFireJob < ApplicationJob
  queue_as :control_plane

  def perform(chat_loop_id, expected_fire_at = nil)
    chat_loop = ChatLoop.find_by(id: chat_loop_id)
    return unless chat_loop&.active?
    return if expected_fire_at.present? && chat_loop.next_fire_at&.iso8601(6) != expected_fire_at

    ChatLoopScheduler.fire!(chat_loop)
  end
end
