SELECT x.id AS row_id, x.step_id
FROM step_detail_values x
WHERE NULLIF(TRIM(x.key), '') IS NULL
