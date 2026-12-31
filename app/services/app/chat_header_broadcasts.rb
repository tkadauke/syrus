module App
  # A chat's header event ("update_header"), which a ChatAttachment sends when
  # it commits. Confirming an Epic proposal attaches the Epic and every Job it
  # files, so one request reloaded the chat and sent the same header once per
  # record -- each costing a dozen queries.
  #
  # Inside `coalescing`, the header is recorded instead of sent, and sent once
  # per chat when the block ends, from the chat's final state. Outside it
  # (background work), it is sent at once, as before. Like every app event, the
  # header is a UI hint: a failure to send one is logged and dropped, never
  # raised into the work.
  module ChatHeaderBroadcasts
    module_function

    def coalescing
      return yield if Current.chat_header_broadcasts

      Current.chat_header_broadcasts = Set.new
      begin
        yield
      ensure
        pending = Current.chat_header_broadcasts
        Current.chat_header_broadcasts = nil
        flush(pending)
      end
    end

    def header_changed(chat_session)
      return unless chat_session

      if (pending = Current.chat_header_broadcasts)
        pending << chat_session.id
      else
        chat_session.reload.broadcast_app_header_update
      end
    end

    def flush(pending)
      return if pending.blank?

      ActiveRecord.after_all_transactions_commit do
        ChatSession.where(id: pending.to_a).find_each do |chat_session|
          chat_session.broadcast_app_header_update
        rescue ActiveRecord::ActiveRecordError => e
          Rails.logger.warn("[ChatHeaderBroadcasts] dropped header for chat ##{chat_session.id}: #{e.class}: #{e.message.to_s.truncate(200)}")
        end
      end
    end
  end
end
