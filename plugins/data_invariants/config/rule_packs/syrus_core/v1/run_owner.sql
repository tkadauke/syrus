SELECT x.id AS row_id, x.job_id, x.step_id
FROM runs x
JOIN steps s ON s.id = x.step_id
JOIN workflows w ON w.id = s.workflow_id
WHERE x.job_id <> w.job_id
