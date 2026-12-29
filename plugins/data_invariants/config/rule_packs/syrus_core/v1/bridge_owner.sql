SELECT x.id AS row_id, x.origin_chat_session_id, x.target_chat_session_id
FROM chat_bridge_threads x
JOIN chat_sessions a ON a.id = x.origin_chat_session_id
JOIN chat_sessions b ON b.id = x.target_chat_session_id
WHERE a.user_id <> b.user_id
