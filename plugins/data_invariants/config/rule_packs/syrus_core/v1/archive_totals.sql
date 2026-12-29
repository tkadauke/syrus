SELECT x.id AS row_id, x.row_count, x.byte_size
FROM retention_archives x
WHERE x.row_count < 0 OR x.byte_size < 0
