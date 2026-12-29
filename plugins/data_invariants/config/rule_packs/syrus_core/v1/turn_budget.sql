SELECT x.id AS row_id, x.agent_max_turns
FROM users x
WHERE x.agent_max_turns NOT BETWEEN 0 AND 1000
