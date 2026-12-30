class ChatWakeup < ApplicationRecord
  belongs_to :chat_session
  belongs_to :user
  # The wakeup whose turn scheduled this one (NY34); nil when a human turn did.
  belongs_to :source_wakeup, class_name: "ChatWakeup", optional: true

  enum :state, { pending: "pending", fired: "fired", cancelled: "cancelled" }

  after_create_commit :enqueue_fire_job

  validates :prompt, presence: true
  validates :fire_at, presence: true

  attribute :metadata, default: -> { {} }

  # A busy chat's wakeup waits for one scheduled retry, recorded in
  # fire_retry_at. Every other fire job for it, and the recurring sweep, stand
  # down while that retry is due; without the record each sweep started
  # another self-re-enqueueing chain, and a chat stuck busy for two days
  # flooded the control-plane queue with thousands of fire jobs a minute.
  RETRY_DELAY = 30.seconds
  # How long past its due time a scheduled retry is still trusted to run
  # before the sweep treats it as lost and offers the wakeup again.
  RETRY_LOST_AFTER = 1.minute
  # Clock skew between the worker and the queue that ran the retry.
  RETRY_CLOCK_TOLERANCE = 1.second

  def enqueue_fire_job
    ChatWakeupFireJob.set(wait_until: fire_at).perform_later(id)
  end

  # Called with the wakeup row locked by the fire job.
  def schedule_fire_retry!(now: Time.current)
    return if fire_retry_at && fire_retry_at > now + RETRY_CLOCK_TOLERANCE

    retry_at = now + RETRY_DELAY
    update!(fire_retry_at: retry_at)
    ChatWakeupFireJob.set(wait_until: retry_at).perform_later(id)
  end

  def fire_retry_outstanding?(now: Time.current)
    fire_retry_at.present? && fire_retry_at > now - RETRY_LOST_AFTER
  end
end
