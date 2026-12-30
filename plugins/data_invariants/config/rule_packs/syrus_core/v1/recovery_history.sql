SELECT x.id AS row_id, x.source_step_id, x.source_workflow_id, x.resulting_step_id, x.resulting_workflow_id
FROM recovery_interventions x
LEFT JOIN steps a ON a.id = x.source_step_id
LEFT JOIN steps b ON b.id = x.resulting_step_id
WHERE a.workflow_id <> x.source_workflow_id OR b.workflow_id <> x.resulting_workflow_id
