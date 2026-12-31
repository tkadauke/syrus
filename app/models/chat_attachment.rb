class ChatAttachment < ApplicationRecord
  ATTACHABLE_TYPES = %w[ Repository Epic Job Document ].freeze

  attr_accessor :suppress_header_broadcast

  belongs_to :chat_session
  belongs_to :attachable, polymorphic: true

  after_commit :broadcast_chat_session_header_update, on: [ :create, :destroy ]
  after_commit :broadcast_chat_media_update, on: [ :create, :destroy ], if: :document_media_attachment?

  before_validation :set_attached_at
  after_save :reset_chat_session_repository_memo
  after_destroy :reset_chat_session_repository_memo

  validates :attached_at, presence: true
  validates :attachable_type, inclusion: { in: ATTACHABLE_TYPES }
  validates :attachable_id, uniqueness: { scope: [ :chat_session_id, :attachable_type ] }
  validate :attachable_belongs_to_chat_user

  private

  def reset_chat_session_repository_memo
    chat_session&.reset_repository_memo
  end

  def broadcast_chat_session_header_update
    return if suppress_header_broadcast
    return if chat_session.destroyed?

    App::ChatHeaderBroadcasts.header_changed(chat_session)
  end

  def broadcast_chat_media_update
    return if chat_session.destroyed?

    AppEvents.broadcast_chat_resource(
      chat_session_id: chat_session_id,
      type: "updated",
      resource: "chat",
      id: chat_session_id,
      changed: [ "media" ]
    )
  end

  def document_media_attachment?
    attachable_type == "Document" && attachable&.content_type.to_s.start_with?("image/")
  end

  def set_attached_at
    self.attached_at ||= Time.current
  end

  def attachable_belongs_to_chat_user
    return unless chat_session && attachable
    return unless attachable.respond_to?(:user_id)
    return if chat_session.user&.admin?

    # This guards all attachment paths, including attached Epics consumed by
    # chat MCP tools, against attaching another user's resource by raw id.
    # Repositories are globally unique and access-controlled via memberships;
    # a user may attach any repository where they are a member.
    if attachable.is_a?(Repository)
      return if Repository.accessible_to(chat_session.user).where(id: attachable.id).exists?
      return if bug_report_repository?(attachable)
    end

    # A Job's "Chat about this" link is available to anyone with at least
    # read access to its repository, not just the Job's creator -- matches
    # the write-tier gate JobChatsController already enforces before this
    # validation ever runs.
    if attachable.is_a?(Job)
      return if attachable.user_id == chat_session.user_id
      return if attachable.repository.member_at_least?(chat_session.user, "read")
    end

    errors.add(:attachable, "must belong to the chat session user") if attachable.user_id != chat_session.user_id
  end

  def bug_report_repository?(repository)
    owner, name = AppSetting.report_issue_repo_slug.to_s.split("/", 2)
    repository.owner == owner && repository.name == name
  end
end
