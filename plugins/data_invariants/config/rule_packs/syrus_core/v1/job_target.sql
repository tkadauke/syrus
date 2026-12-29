SELECT x.id AS row_id, x.job_id, x.depends_on_job_id, x.depends_on_epic_id, x.unresolved_chat_proposal_id
FROM job_dependencies x
WHERE x.job_id = x.depends_on_job_id
   OR (x.depends_on_job_id IS NOT NULL)
    + (x.depends_on_epic_id IS NOT NULL)
    + (x.unresolved_chat_proposal_id IS NOT NULL)
    + (x.unresolved_number IS NOT NULL OR NULLIF(TRIM(x.unresolved_owner), '') IS NOT NULL OR NULLIF(TRIM(x.unresolved_repo), '') IS NOT NULL) <> 1
   OR (x.unresolved_number IS NOT NULL AND (NULLIF(TRIM(x.unresolved_owner), '') IS NULL OR NULLIF(TRIM(x.unresolved_repo), '') IS NULL))
   OR (x.unresolved_number IS NULL AND (NULLIF(TRIM(x.unresolved_owner), '') IS NOT NULL OR NULLIF(TRIM(x.unresolved_repo), '') IS NOT NULL))
