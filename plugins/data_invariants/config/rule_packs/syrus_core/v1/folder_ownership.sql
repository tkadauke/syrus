SELECT x.id AS row_id, x.kind, x.user_id
FROM smart_folders x
WHERE (x.kind = 'builtin') <> (x.user_id IS NULL)
