SELECT x.id AS row_id, x.agentic_access_enabled
FROM kubernetes_clusters x
WHERE NULLIF(TRIM(x.api_server_url), '') IS NULL OR NULLIF(TRIM(x.label), '') IS NULL
