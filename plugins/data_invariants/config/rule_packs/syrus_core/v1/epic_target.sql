SELECT x.id AS row_id, x.epic_id, x.depends_on_job_id, x.depends_on_epic_id, x.unresolved_chat_proposal_id
FROM epic_dependencies x
WHERE x.epic_id = x.depends_on_epic_id
   OR (x.depends_on_job_id IS NOT NULL)
    + (x.depends_on_epic_id IS NOT NULL)
    + (x.unresolved_chat_proposal_id IS NOT NULL) <> 1
