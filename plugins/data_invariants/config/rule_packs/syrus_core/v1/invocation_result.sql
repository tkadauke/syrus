SELECT x.id AS row_id, x.pending_action_item_id, x.state, x.result_status, x.executed_at
FROM authorized_invocations x
WHERE x.state IN ('succeeded','failed')
  AND (x.executed_at IS NULL OR x.result_status IS NULL OR x.result_status <> x.state)
