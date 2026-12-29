SELECT x.id AS row_id, x.credential_generation, x.recovered_credential_generation
FROM provider_accounts x
WHERE x.credential_generation < 1 OR x.recovered_credential_generation < 0
   OR x.recovered_credential_generation > x.credential_generation
