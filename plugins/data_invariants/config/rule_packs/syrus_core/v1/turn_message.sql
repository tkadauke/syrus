SELECT x.id AS row_id, x.chat_session_id, x.chat_turn_message_id
FROM chat_messages x
JOIN chat_messages m ON m.id = x.chat_turn_message_id
WHERE m.chat_session_id <> x.chat_session_id OR m.id = x.id
