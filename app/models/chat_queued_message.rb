class ChatQueuedMessage < ApplicationRecord
  INTERNAL_ROLE_KEY = "_role".freeze
  INTERNAL_SENDER_USER_ID_KEY = "_sender_user_id".freeze
  PROMOTABLE_ROLES = %w[ user system ].freeze

  belongs_to :chat_session
  has_many :chat_file_attachments, as: :attachable, dependent: :nullify

  after_commit :broadcast_chat_controls
  after_commit -> { ChatFileAttachment.claim_for(self) }, on: %i[create update], if: :saved_change_to_content?

  validates :content, presence: true
  validate :text_is_present

  scope :pending, -> { where(delivered_at: nil) }

  def text
    draft_content.text
  end

  def draft_content
    ChatDraftContent.from_record(self)
  end

  # A message that carries media (a walkthrough video or file/image attachments)
  # is valid with no text — the media IS the message. Only a bodyless, medialess
  # message is blank.
  def carries_media?
    draft_content.media?
  end

  def promoted_role
    return "system" if goal_continuation? || loop_iteration? || authorization_continuation?

    role = content.is_a?(Hash) ? content[INTERNAL_ROLE_KEY].to_s : ""
    PROMOTABLE_ROLES.include?(role) ? role : "user"
  end

  def promoted_content
    return content unless content.is_a?(Hash)

    content.except(INTERNAL_ROLE_KEY, INTERNAL_SENDER_USER_ID_KEY)
  end

  def promoted_sender_user_id
    return unless promoted_role == "user" && content.is_a?(Hash)

    content[INTERNAL_SENDER_USER_ID_KEY]
  end

  def visible_queued_draft?
    promoted_role == "user"
  end

  def authorization_continuation?
    content.is_a?(Hash) && content["authorization_continuation"] == true
  end

  def loop_iteration?
    content.is_a?(Hash) && content["source"] == "chat_loop_iteration" && content["chat_loop_id"].present?
  end

  private

  def text_is_present
    return if carries_media?

    errors.add(:content, "can't be blank") if text.blank?
  end

  def broadcast_chat_controls
    chat_session.broadcast_controls
  end

  def goal_continuation?
    content.is_a?(Hash) && content["goal_continuation"] == true
  end
end
