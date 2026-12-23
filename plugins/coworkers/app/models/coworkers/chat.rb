class Coworkers::Chat < Syrus::Host::Record
  self.table_name = "coworker_chats"
  ROLES = %w[main side mention].freeze

  belongs_to :coworker, inverse_of: :coworker_chats, optional: true
  belongs_to :chat_session
  belongs_to :source_chat_session, class_name: "ChatSession", optional: true
  validates :chat_session_id, uniqueness: true
  validates :role, inclusion: { in: ROLES }
  validates :source_chat_session_id, presence: true, if: :mention?
  validates :source_chat_session_id, absence: true, unless: :mention?
  validates :coworker_id, uniqueness: { scope: :source_chat_session_id }, if: :mention?
  validates :coworker_id, uniqueness: { conditions: -> { where(role: "main") } }, if: :main?
  validate :chat_and_coworker_share_owner
  after_save :refresh_chat_session_link

  def main? = role == "main"
  def mention? = role == "mention"
  def unsaved_workspace? = unsaved_workspace_branch.present?
  def archived_identity? = coworker_id.nil? && archived_coworker_handle.present?

  def unsaved_workspace_json
    return unless unsaved_workspace?
    { branch: unsaved_workspace_branch, path: unsaved_workspace_path, last_error: unsaved_workspace_error,
      failure_kind: unsaved_workspace_failure_kind, operation: unsaved_workspace_operation,
      first_failed_at: unsaved_workspace_first_failed_at&.iso8601, last_failed_at: unsaved_workspace_last_failed_at&.iso8601,
      attempt_count: unsaved_workspace_attempt_count.to_i, retry_exhausted: unsaved_workspace_retry_exhausted_at.present? }
  end

  private

  # A chat session instance that already cached "no coworker link" must see the
  # link created for it, not keep answering as a plain chat.
  def refresh_chat_session_link
    return unless chat_session&.class&.reflect_on_association(:coworker_chat)

    chat_session.association(:coworker_chat).target = self
  end

  def chat_and_coworker_share_owner
    return if coworker.nil? || chat_session.nil?
    return if coworker.owner_user_id == chat_session.user_id

    errors.add(:chat_session, "must be owned by the coworker's owner")
  end
end
