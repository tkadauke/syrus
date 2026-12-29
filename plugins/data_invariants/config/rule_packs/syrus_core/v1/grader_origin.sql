SELECT x.id AS row_id, x.run_id, x.step_id, x.workflow_id
FROM grader_conclusions x
LEFT JOIN runs r ON r.id = x.run_id
LEFT JOIN steps s ON s.id = x.step_id
WHERE r.step_id <> x.step_id OR s.workflow_id <> x.workflow_id OR r.job_id <> x.job_id
