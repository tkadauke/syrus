SELECT x.id AS row_id, x.revoked_by_user_id, x.revoked_at
FROM permission_leases x
WHERE (x.revoked_at IS NULL) <> (x.revoked_by_user_id IS NULL)
