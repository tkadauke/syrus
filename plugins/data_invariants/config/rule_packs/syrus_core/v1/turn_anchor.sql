SELECT x.id AS row_id, x.current_turn_message_id, x.turn_in_flight
FROM chat_sessions x
LEFT JOIN chat_messages m ON m.id = x.current_turn_message_id
WHERE x.current_turn_message_id IS NOT NULL
  AND (m.id IS NULL OR m.chat_session_id <> x.id OR COALESCE(x.turn_in_flight, 0) <> 1)
