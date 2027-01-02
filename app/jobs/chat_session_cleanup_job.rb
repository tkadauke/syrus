# Removes everything a deleted chat leaves behind after the archive
# transaction commits: the chat workspace directory, the per-chat agent
# homes under agent_homes/chats/<id>/, and the FTS search-index rows.
# This is local checkout state, not audit history, so it is purged even
# though the ChatSession row itself is only soft-deleted (see
# ChatSession#soft_delete_by!) and remains in the DB.
#
# Enqueued from ChatSession's after_update_commit on the deleted_at
# transition (or after_destroy_commit for an actual row destroy, e.g.
# from the console), so a rolled-back transaction never fires it, and it
# runs on the `chat` queue — i.e. on the worker pod, where the workspace
# PVC is actually mounted. The web pod that served the DELETE request has
# no workspace filesystem, so an inline rm_rf there was a silent no-op in
# the documented K8s topology.
#
# The FTS purge also runs here, after the ChatSession is gone or marked
# deleted: a concurrently-running IndexChatMessageJob re-checks the
# chat's active status before inserting (see ChatMessageSearchIndex.insert),
# so purging post-commit closes the re-insert race that an earlier check
# left open.
#
# Inputs are validated, never trusted: the integer chat id re-derives
# every path via the ChatWorkspace helpers, and the recorded
# workspace_path (captured off the row before destroy) is only honored
# when it resolves strictly inside SYRUS_DATA_ROOT.
class ChatSessionCleanupJob < ApplicationJob
  queue_as :chat

  # Cleanup must not race a turn or provider switch that already owns this
  # chat. Deleted-session guards make queued work a no-op; this lock ensures
  # an already-running agent has terminated before its files are removed.
  limits_concurrency to: 1,
                     group: ChatTurnJob::CONCURRENCY_GROUP,
                     key: ->(chat_session_id, *) { "chat:#{chat_session_id}" },
                     duration: 30.minutes

  def perform(chat_session_id, recorded_workspace_path = nil)
    id = Integer(chat_session_id, exception: false)
    return unless id&.positive?
    # Only clean up after chats that are actually gone or soft-deleted. A
    # live chat's workspace must never be deleted out from under it.
    ChatSession.transaction do
      # Serialize the check and purge with restore_from_archive!.
      chat_session = ChatSession.lock.find_by(id: id)
      next if chat_session && !chat_session.deleted?

      ChatWorkspace.remove_artifacts_for_id!(id, recorded_workspace_path: recorded_workspace_path)
      ChatMessageSearchIndex.delete_for_chat_session(id)
    end
  end
end
