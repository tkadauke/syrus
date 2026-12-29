SELECT x.id AS row_id, x.job_id, x.merge_train_id
FROM merge_train_members x
JOIN merge_trains t ON t.id = x.merge_train_id
JOIN jobs j ON j.id = x.job_id
JOIN repositories r ON r.id = j.repository_id
WHERE j.repository_id <> t.repository_id
  AND (r.upstream_repository_id IS NULL OR r.upstream_repository_id <> t.repository_id)
