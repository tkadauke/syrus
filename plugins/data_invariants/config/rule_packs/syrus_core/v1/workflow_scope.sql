SELECT x.id AS row_id, x.workflow_id, x.scope_id
FROM work_units x
JOIN workflows w ON w.id = x.workflow_id
WHERE x.scope_type = 'job' AND x.scope_id <> w.job_id
