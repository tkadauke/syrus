SELECT x.id AS row_id, x.chat_session_id, x.user_id
FROM chat_goals x
JOIN chat_sessions c ON c.id = x.chat_session_id
WHERE x.user_id <> c.user_id
