SELECT x.id AS row_id, x.state, x.parent_job_id, x.finished_at
FROM jobs x
WHERE (x.state = 'closed' AND x.finished_at IS NULL) OR x.parent_job_id = x.id
