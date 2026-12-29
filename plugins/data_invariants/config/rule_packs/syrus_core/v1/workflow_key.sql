SELECT x.id AS row_id, x.workflow_id
FROM workflow_artifact_values x
WHERE NULLIF(TRIM(x.key), '') IS NULL
