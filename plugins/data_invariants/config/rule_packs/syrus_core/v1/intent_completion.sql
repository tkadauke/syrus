SELECT x.id AS row_id, x.state, x.satisfied_at, x.cancelled_at
FROM work_intents x
WHERE (x.state = 'satisfied' AND x.satisfied_at IS NULL)
   OR (x.state = 'cancelled' AND x.cancelled_at IS NULL)
   OR x.superseded_by_work_intent_id = x.id
