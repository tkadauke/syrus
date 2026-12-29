SELECT x.id AS row_id, x.runtime_session_id, x.state, x.mode, x.active_group_key
FROM runtime_control_leases x
WHERE CASE
  WHEN x.state = 'active' AND x.mode IN ('input','build','lifecycle') THEN
    x.active_group_key IS NULL OR x.runtime_session_id IS NULL
    OR x.active_group_key <> CONCAT(x.runtime_session_id, CASE WHEN x.mode = 'input' THEN ':input' ELSE ':build_lifecycle' END)
    OR CAST(x.active_group_key AS BINARY) <> CAST(CONCAT(x.runtime_session_id, CASE WHEN x.mode = 'input' THEN ':input' ELSE ':build_lifecycle' END) AS BINARY)
  ELSE x.active_group_key IS NOT NULL
END
