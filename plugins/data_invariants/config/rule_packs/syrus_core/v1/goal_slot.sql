SELECT x.id AS row_id, x.chat_session_id, x.status
FROM chat_goals x
WHERE (x.status IN ('active','paused') AND COALESCE(x.active_slot, '') <> 'active')
   OR (x.status NOT IN ('active','paused') AND x.active_slot IS NOT NULL)
