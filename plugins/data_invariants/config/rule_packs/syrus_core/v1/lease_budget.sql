SELECT x.id AS row_id, x.used_count, x.max_uses
FROM permission_leases x
WHERE x.used_count < 0 OR x.max_uses <= 0 OR x.used_count > x.max_uses
