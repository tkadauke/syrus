SELECT x.id AS row_id, x.state, x.finished_at
FROM merge_trains x
WHERE (x.state IN ('succeeded','failed','cancelled') AND x.finished_at IS NULL)
   OR (x.state = 'landing' AND NULLIF(TRIM(x.integration_sha), '') IS NULL)
