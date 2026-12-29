SELECT x.id AS row_id, x.workflow_id, x.next_step_id
FROM steps x
LEFT JOIN steps s ON s.id = x.next_step_id
WHERE x.next_step_id IS NOT NULL AND (s.id IS NULL OR s.id = x.id OR s.workflow_id <> x.workflow_id)
