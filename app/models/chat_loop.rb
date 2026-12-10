class ChatLoop < ApplicationRecord
  STATUSES = %w[active paused stopped completed].freeze
  CADENCES = %w[immediate periodic].freeze
  NON_TERMINAL_STATUSES = %w[active paused].freeze
  ACTIVE_SLOT = "active".freeze
  MIN_INTERVAL_SECONDS = 1.minute.to_i
  DEFAULT_LIFETIME = 30.days

  belongs_to :chat_session
  belongs_to :user

  enum :status, STATUSES.index_with(&:itself), validate: true
  enum :cadence, CADENCES.index_with(&:itself), validate: true

  before_validation :sync_active_slot

  validates :prompt, presence: true
  validates :active_slot, uniqueness: { scope: :chat_session_id }, allow_nil: true
  validates :iteration_count, :max_iterations, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :interval_seconds, numericality: { only_integer: true, greater_than_or_equal_to: MIN_INTERVAL_SECONDS }, if: :periodic?
  validate :owner_matches_chat

  scope :non_terminal, -> { where(status: NON_TERMINAL_STATUSES) }
  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  def expired?(at = Time.current) = expires_at <= at
  def terminal? = stopped? || completed?

  def pause!
    return true if paused?
    return false if terminal?

    update!(status: "paused", paused_at: Time.current, next_fire_at: nil, pending_iteration: false)
    cancel_pending_message!
  end

  def resume!
    return true if active?
    return false if terminal? || expired?

    update!(status: "active", paused_at: nil)
    ChatLoopScheduler.schedule!(self)
    true
  end

  def stop!(reason: "stopped")
    return true if stopped?
    return false if completed?

    update!(status: "stopped", stopped_at: Time.current, terminal_reason: reason, next_fire_at: nil, pending_iteration: false)
    cancel_pending_message!
    true
  end

  def complete!(reason: "completed")
    return true if completed?
    return false if stopped?

    update!(status: "completed", completed_at: Time.current, terminal_reason: reason, next_fire_at: nil, pending_iteration: false)
    cancel_pending_message!
    true
  end

  def state_payload
    { id: id, prompt: prompt, cadence: cadence, interval_seconds: interval_seconds, status: status,
      iteration_count: iteration_count, pending_iteration: pending_iteration?, turn_in_flight: turn_in_flight?,
      next_fire_at: next_fire_at&.iso8601, expires_at: expires_at&.iso8601 }
  end

  private

  def sync_active_slot
    self.active_slot = NON_TERMINAL_STATUSES.include?(status) ? ACTIVE_SLOT : nil
  end

  def owner_matches_chat
    errors.add(:user, I18n.t("chat_loops.errors.owner_mismatch")) if chat_session && user_id != chat_session.user_id
  end

  def cancel_pending_message!
    chat_session.chat_queued_messages.pending.where("content LIKE ?", "%\"chat_loop_id\":#{id}%").destroy_all
  end
end
