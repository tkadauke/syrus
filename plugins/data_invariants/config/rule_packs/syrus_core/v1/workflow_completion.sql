SELECT x.id AS row_id, x.state, x.finished_at
FROM workflows x
WHERE x.state IN ('failed','cancelled','succeeded') AND x.finished_at IS NULL
