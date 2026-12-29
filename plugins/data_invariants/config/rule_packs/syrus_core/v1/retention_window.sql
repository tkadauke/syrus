SELECT x.id AS row_id, x.retention_seconds
FROM retention_policy_settings x
WHERE x.retention_seconds <= 0
