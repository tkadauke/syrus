SELECT x.id AS row_id, x.chat_session_id, x.root_user_message_id, x.user_message_id, x.retry_message_id
FROM chat_turn_auto_retry_attempts x
JOIN chat_messages a ON a.id = x.root_user_message_id
JOIN chat_messages b ON b.id = x.user_message_id
LEFT JOIN chat_messages c ON c.id = x.retry_message_id
WHERE x.chat_session_id <> a.chat_session_id OR x.chat_session_id <> b.chat_session_id
   OR x.chat_session_id <> c.chat_session_id
