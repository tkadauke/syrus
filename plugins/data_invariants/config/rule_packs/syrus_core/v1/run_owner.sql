SELECT x.id AS row_id, x.job_id, x.step_id, x.user_id, w.user_id AS workflow_user_id
FROM runs x
JOIN steps s ON s.id = x.step_id
JOIN workflows w ON w.id = s.workflow_id
WHERE x.job_id <> w.job_id OR x.user_id <> w.user_id
