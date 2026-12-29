SELECT x.id AS row_id, x.epic_id, x.priority, x.state
FROM merge_trains x
WHERE (x.epic_id IS NULL) = (NULLIF(TRIM(x.priority), '') IS NULL)
