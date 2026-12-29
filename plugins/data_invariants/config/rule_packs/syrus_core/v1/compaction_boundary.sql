SELECT x.id AS row_id, x.chat_session_id, x.compacted_through_message_id
FROM chat_context_checkpoints x
JOIN chat_messages m ON m.id = x.compacted_through_message_id
WHERE x.chat_session_id <> m.chat_session_id
