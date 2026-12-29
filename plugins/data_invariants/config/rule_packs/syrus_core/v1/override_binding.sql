SELECT x.id AS row_id, x.job_id, x.workflow_id, x.step_id
FROM workflow_outcome_overrides x
LEFT JOIN workflows w ON w.id = x.workflow_id
LEFT JOIN steps s ON s.id = x.step_id
WHERE w.job_id <> x.job_id OR (x.step_id IS NOT NULL AND (w.id IS NULL OR s.workflow_id <> w.id))
   OR NULLIF(TRIM(x.evidence_digest), '') IS NULL
   OR NULLIF(TRIM(x.candidate_head_sha), '') IS NULL
   OR (NULLIF(TRIM(x.plan_version), '') IS NULL AND NULLIF(TRIM(x.prompt_version), '') IS NULL)
