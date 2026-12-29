SELECT x.id AS row_id, x.repository_id, x.status, x.in_flight
FROM repository_execution_probes x
WHERE (x.status IN ('queued','running') AND COALESCE(x.in_flight, 0) <> 1)
   OR (x.status NOT IN ('queued','running') AND x.in_flight IS NOT NULL)
