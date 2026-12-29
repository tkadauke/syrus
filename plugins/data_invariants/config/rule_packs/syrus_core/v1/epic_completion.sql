SELECT x.id AS row_id, x.state, x.done_at
FROM epics x
WHERE x.state = 'done' AND x.done_at IS NULL
