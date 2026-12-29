SELECT x.id AS row_id, x.port
FROM mysql_connections x
WHERE x.port NOT BETWEEN 1 AND 65535
