SELECT x.id AS row_id, x.run_id, x.step_id, x.workflow_id
FROM workflow_visual_evidences x
JOIN runs r ON r.id = x.run_id
JOIN steps s ON s.id = r.step_id
WHERE x.step_id <> r.step_id OR x.workflow_id <> s.workflow_id
