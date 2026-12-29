SELECT x.id AS row_id, x.sql_count, x.slow_sql_count
FROM performance_log_events x
WHERE x.sql_count < 0 OR x.slow_sql_count < 0
