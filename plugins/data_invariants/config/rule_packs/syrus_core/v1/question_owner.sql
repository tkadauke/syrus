SELECT x.id AS row_id, x.chat_session_id, x.run_id
FROM chat_agent_questions x
WHERE (x.chat_session_id IS NULL) = (x.run_id IS NULL)
