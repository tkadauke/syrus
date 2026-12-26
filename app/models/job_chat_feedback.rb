class JobChatFeedback < ApplicationRecord
  STATUSES = %w[pending applied].freeze

  belongs_to :job
  belongs_to :workflow, optional: true
  belongs_to :chat_session, optional: true

  validates :feedback, presence: true
  validates :status, inclusion: { in: STATUSES }
  enum :status, STATUSES.index_with(&:itself), validate: true

  scope :pending, -> { where(status: "pending") }
  scope :oldest_first, -> { order(:created_at, :id) }

  def apply!(workflow:)
    update!(status: "applied", applied_at: Time.current, workflow: workflow)
  end
end
