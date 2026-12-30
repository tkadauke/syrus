SELECT x.id AS row_id, x.work_unit_id, x.released_at
FROM work_unit_locks x
WHERE (x.released_at IS NULL AND (x.active_lock_key IS NULL OR x.active_lock_key <> x.lock_key))
   OR (x.released_at IS NOT NULL AND x.active_lock_key IS NOT NULL)
