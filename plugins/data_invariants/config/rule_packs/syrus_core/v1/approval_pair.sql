SELECT x.id AS row_id, x.state, x.approved_at, x.approved_via
FROM jobs x
WHERE (x.approved_at IS NULL) <> (x.approved_via IS NULL)
