SELECT x.id AS row_id, x.landing_queue_position, x.landing_queue_entry_position, x.landing_queue_cached_at
FROM jobs x
WHERE x.landing_queue_position IS NOT NULL
  AND (x.landing_queue_position < 1 OR x.landing_queue_entry_position IS NULL
    OR x.landing_queue_cached_at IS NULL OR x.landing_queue_entry_key IS NULL)
