SELECT x.id AS row_id, x.runtime_session_id, x.state, x.mode
FROM runtime_control_leases x
WHERE (x.state = 'active' AND x.mode IN ('input','build','lifecycle')) <> (x.active_group_key IS NOT NULL)
