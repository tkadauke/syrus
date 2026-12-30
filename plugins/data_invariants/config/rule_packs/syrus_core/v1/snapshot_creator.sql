SELECT x.id AS row_id, x.workflow_id, x.creator_step_id
FROM workflow_source_snapshots x
JOIN steps s ON s.id = x.creator_step_id
WHERE s.workflow_id <> x.workflow_id OR NULLIF(TRIM(x.source_sha), '') IS NULL
   OR (NULLIF(TRIM(x.tree_sha), '') IS NULL AND NULLIF(TRIM(x.fingerprint), '') IS NULL)
