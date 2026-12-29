SELECT x.id AS row_id, x.state, x.step_id
FROM runs x
JOIN steps s ON s.id = x.step_id
JOIN workflows w ON w.id = s.workflow_id
WHERE x.state = 'queued' AND (s.state IN ('failed','cancelled','succeeded','skipped')
  OR w.state IN ('failed','cancelled','succeeded'))
