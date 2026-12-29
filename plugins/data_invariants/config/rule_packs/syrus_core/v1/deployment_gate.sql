SELECT x.id AS row_id, x.job_id, x.depends_on_job_id, x.satisfaction_mode
FROM job_dependencies x
WHERE (x.satisfaction_mode = 'deployment_stage' AND
  (x.depends_on_job_id IS NULL OR NULLIF(TRIM(x.required_deployment_stage_name), '') IS NULL))
   OR (x.satisfaction_mode <> 'deployment_stage' AND NULLIF(TRIM(x.required_deployment_stage_name), '') IS NOT NULL)
