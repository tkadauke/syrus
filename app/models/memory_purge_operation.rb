class MemoryPurgeOperation < ApplicationRecord
  LAST_ERROR_MAX_BYTES = 4.kilobytes
  STATES = %w[pending enqueued running failed completed overridden].freeze

  belongs_to :user, optional: true
  belongs_to :overridden_by_user, class_name: "User", optional: true

  validates :provider_key, :provider_name, presence: true
  validates :state, inclusion: { in: STATES }
  validates :provider_key, uniqueness: { scope: :user_id }
  validates :override_reason, presence: true, if: :overridden?

  scope :resolved, -> { where(state: %w[completed overridden]) }
  scope :unresolved, -> { where.not(state: %w[completed overridden]) }

  def resolved? = completed? || overridden?
  def completed? = state == "completed"
  def overridden? = state == "overridden"
  def running? = state == "running"
  def enqueued? = state == "enqueued"

  def self.safe_error(error)
    "#{error.class}: #{CommandRedactor.redact(error.message)}".safe_byteslice(0, LAST_ERROR_MAX_BYTES)
  end

  def override!(actor:, reason:)
    raise ArgumentError, "override reason is required" if reason.to_s.strip.blank?
    raise ArgumentError, "administrator required" unless actor&.admin?

    update!(state: "overridden", overridden_at: Time.current, overridden_by_user: actor,
      override_reason: reason.to_s.strip, last_error: nil)
    AdminAction.log!(user: actor, action: :override_memory_purge,
      params: { target_user_id: user_id, provider: provider_key, reason: override_reason })
  end
end
