class LiveActivity < ApplicationRecord
  MAX_PER_USER = 3
  LIFETIME = 8.hours

  belongs_to :user
  belongs_to :job
  belongs_to :mobile_device

  validates :activity_id, :push_token, :started_at, :expires_at, presence: true
  validates :activity_id, uniqueness: true
  validates :push_token, format: { with: /\A[0-9a-f]+\z/ }
  scope :active, -> { where(ended_at: nil).where("expires_at > ?", Time.current) }

  def end!
    update!(ended_at: Time.current) unless ended_at?
  end
end
