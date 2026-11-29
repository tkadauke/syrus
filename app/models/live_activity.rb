class LiveActivity < ApplicationRecord
  MAX_ACTIVE_PER_USER = 3
  LIFETIME = 8.hours

  belongs_to :user
  belongs_to :job
  belongs_to :mobile_device

  scope :active, -> { where(ended_at: nil).where("stale_at > ?", Time.current) }

  validates :activity_id, :push_token, :server_identifier, :started_at, :stale_at, presence: true
  validates :activity_id, uniqueness: true
  validates :push_token, format: { with: /\A[0-9a-f]+\z/ }, length: { in: 2..512 }
  validate :ownership_matches

  def end!(at: Time.current)
    update!(ended_at: at) unless ended_at?
  end

  private

  def ownership_matches
    errors.add(:job, "must be visible to the activity owner") unless job && JobPolicy.new(user, job).show?
    errors.add(:mobile_device, "must belong to the activity owner") unless mobile_device&.user_id == user_id
    errors.add(:server_identifier, "does not match the selected server") unless mobile_device&.server_identifier == server_identifier
  end
end
