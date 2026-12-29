SELECT x.id AS row_id, x.epic_id, x.repository_id, x.user_id
FROM jobs x
JOIN epics e ON e.id = x.epic_id
JOIN repositories r ON r.id = x.repository_id
WHERE x.user_id <> e.user_id OR (x.repository_id <> e.repository_id
  AND (r.upstream_repository_id IS NULL OR r.upstream_repository_id <> e.repository_id))
