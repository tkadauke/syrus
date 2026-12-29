SELECT x.id AS row_id, x.job_id, x.workflow_id, x.step_id, x.run_id
FROM workflow_activity_events x
LEFT JOIN runs r ON r.id = x.run_id
LEFT JOIN steps s ON s.id = x.step_id
LEFT JOIN workflows w ON w.id = x.workflow_id
WHERE r.step_id <> x.step_id OR s.workflow_id <> x.workflow_id OR w.job_id <> x.job_id
