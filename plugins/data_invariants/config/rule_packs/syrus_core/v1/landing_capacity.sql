SELECT x.id AS row_id, x.landing_concurrency
FROM repositories x
WHERE x.landing_concurrency NOT BETWEEN 1 AND 5
