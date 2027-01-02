class RecoveryWorkspaceResetJob < ApplicationJob
  queue_as :chat
  limits_concurrency to: 1, group: ChatTurnJob::CONCURRENCY_GROUP,
    key: ->(chat_id, *) { "chat:#{chat_id}" }, duration: 30.minutes

  def perform(chat_id, audit_id, revision)
    audit = AdminAction.find_by!(id: audit_id, action: "request_workspace_reset")
    user = audit.user
    request = audit.params
    provider = Actions::Providers::Recovery
    chat = provider.coding_chats(user).find_by(id: chat_id)
    raise Actions::RecoveryRequest::Stale unless chat && audit.performed_at > 5.minutes.ago
    user.with_lock do
      chat.lock!
      repository = chat.repository
      raise Actions::RecoveryRequest::Stale unless provider.allowed?(user) && provider.enabled?("reset_workspace") &&
        provider.revision(chat) == revision && request["chat_id"] == chat.id && !chat.turn_in_flight? && !chat.shell_command_in_flight? &&
        repository && !repository.archived_at && repository.id == request["repository_id"] && repository.default_branch == request["default_branch"]
      checkout = ChatWorkspace.coding_checkout_snapshot(chat, repository)
      raise Actions::RecoveryRequest::Stale unless checkout[:exists] && checkout[:current_branch] == request["branch"] &&
        checkout[:full_head_sha] == request["head_sha"] && chat.coding_checkout_branch == request["branch"]

      chat.save!
    end
    ChatWorkspace.reset_coding_workspace!(chat, chat.repository, confirm_discard: true)
    AdminAction.log!(user:, action: "reset_workspace", params: { request_id: audit_id, chat_id: })
    notify(chat, :reset)
  rescue Actions::RecoveryRequest::Stale, ChatWorkspace::ResetRefused
    AdminAction.log!(user:, action: "workspace_reset_refused", params: { request_id: audit_id, chat_id: })
    notify(chat, :stale) if chat
  rescue GitRunner::GitError, GithubCredentialsUnavailable => error
    AdminAction.log!(user:, action: "workspace_reset_failed", params: { request_id: audit_id, chat_id:, error: error.class.name })
    notify(chat, :failed)
    raise
  end

  private

  def notify(chat, outcome)
    chat.messages.create!(role: "assistant", content: { "text" => I18n.t("recovery_actions.#{outcome}", locale: chat.user.locale) })
  end
end
