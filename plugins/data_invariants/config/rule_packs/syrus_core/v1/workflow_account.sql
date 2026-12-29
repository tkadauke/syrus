SELECT x.id AS row_id, x.user_id, x.agent_provider, x.provider_account_id
FROM workflows x
LEFT JOIN provider_accounts a ON a.id = x.provider_account_id
WHERE x.provider_account_id IS NOT NULL
  AND (a.id IS NULL OR a.user_id <> x.user_id OR a.provider_key <> x.agent_provider
    OR CAST(a.provider_key AS BINARY) <> CAST(x.agent_provider AS BINARY))
