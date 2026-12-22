# Transient chat-lock error handling extracted from ChatsController: renders
# the retry-after response for a temporary per-Job lock and inspects an error
# chain to detect the transient lock case. Kept private on include.
module ChatLockErrors
  private

  def render_temporary_chat_lock_error
    render_error(
      "temporary_lock",
      "Chat request was blocked by a temporary database lock. Try again.",
      status: :service_unavailable
    )
  end

  def transient_chat_lock_error?(error)
    TransientDatabaseError.lock_contention?(error) || TransientDatabaseError.statement_timeout?(error)
  end

  def error_chain(error)
    chain = []
    while error && !chain.include?(error)
      chain << error
      error = error.cause
    end
    chain
  end
end
