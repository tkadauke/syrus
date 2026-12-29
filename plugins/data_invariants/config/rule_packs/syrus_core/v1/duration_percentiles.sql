SELECT x.id AS row_id, x.sample_count, x.p50_duration_seconds, x.p90_duration_seconds, x.p99_duration_seconds
FROM workflow_step_resource_profiles x
WHERE x.sample_count < 0 OR x.p50_duration_seconds > x.p90_duration_seconds
   OR x.p90_duration_seconds > x.p99_duration_seconds OR x.p50_duration_seconds > x.p99_duration_seconds
