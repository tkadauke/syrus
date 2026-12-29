SELECT x.id AS row_id, x.state, x.run_id, x.submitted_at, x.stale_at, x.failed_at
FROM review_evidences x
WHERE NULLIF(TRIM(x.reviewed_head_sha), '') IS NULL OR NULLIF(TRIM(x.reviewed_base_sha), '') IS NULL
   OR NULLIF(TRIM(x.canonical_diff_sha256), '') IS NULL
   OR (x.state = 'submitted' AND x.submitted_at IS NULL)
   OR (x.state = 'stale' AND x.stale_at IS NULL)
   OR (x.state = 'failed' AND x.failed_at IS NULL)
