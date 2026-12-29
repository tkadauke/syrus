module App
  module DependencyStatusSql
    private

    def epic_dependency_blocking_exists_sql(epic_table)
      <<~SQL.squish
        EXISTS (
          SELECT 1
          FROM epic_dependencies release_dependencies
          LEFT JOIN jobs release_dependency_jobs ON release_dependency_jobs.id = release_dependencies.depends_on_job_id
          LEFT JOIN epics release_dependency_epics ON release_dependency_epics.id = release_dependencies.depends_on_epic_id
          WHERE release_dependencies.epic_id = #{epic_table}.id
            AND (
              (
                release_dependencies.depends_on_job_id IS NULL
                AND release_dependencies.depends_on_epic_id IS NULL
              )
              OR (
                release_dependencies.depends_on_job_id IS NOT NULL
                AND NOT COALESCE(#{job_dependency_succeeded_sql(nil, "release_dependencies", "release_dependency_jobs")}, FALSE)
              )
              OR (
                release_dependencies.depends_on_epic_id IS NOT NULL
                AND (
                  release_dependency_epics.id IS NULL
                  OR release_dependency_epics.state != 'done'
                )
              )
            )
        )
      SQL
    end

    def job_dependency_succeeded_sql(job_table, dependency_table, dependency_job_table)
      # Only Job-to-Job edges allow approval within the same train.
      downstream_epic = job_table ? "#{job_table}.epic_id" : "NULL"
      landed_closure_reasons = JobDependency::SatisfactionModes::Landed::LANDED_CLOSURE_REASONS
        .map { |reason| ActiveRecord::Base.connection.quote(reason) }
        .join(", ")

      <<~SQL.squish
        (
          (
            #{dependency_table}.satisfaction_mode = 'closed'
            AND #{dependency_job_table}.state = 'closed'
          )
          OR (
            #{dependency_table}.satisfaction_mode = 'landed'
            AND #{dependency_job_table}.state = 'closed'
            AND (
              (#{dependency_job_table}.closure_reason = 'not_needed')
              OR (
                #{dependency_job_table}.landed_sha IS NOT NULL
                AND TRIM(#{dependency_job_table}.landed_sha) != ''
                AND #{dependency_job_table}.closure_reason IN (#{landed_closure_reasons})
              )
            )
          )
          OR (
            #{dependency_table}.satisfaction_mode = 'deployment_stage'
            AND EXISTS (
              SELECT 1
              FROM job_deployment_stage_statuses dependency_stage_statuses
              WHERE dependency_stage_statuses.job_id = #{dependency_job_table}.id
                AND dependency_stage_statuses.stage_name = #{dependency_table}.required_deployment_stage_name
            )
          )
          OR (
            #{dependency_table}.satisfaction_mode = 'success'
            AND (
              #{job_success_sql(dependency_job_table)}
              OR (
                #{downstream_epic} IS NOT NULL
                AND #{dependency_job_table}.epic_id = #{downstream_epic}
                AND #{dependency_job_table}.state IN ('approved', 'landing')
              )
            )
          )
        )
      SQL
    end

    def job_success_sql(table_name)
      sanitized_success_reasons = Job::SUCCESSFUL_CLOSURE_REASONS.map { |reason| ActiveRecord::Base.connection.quote(reason) }.join(", ")
      "(#{table_name}.state = 'closed' AND #{table_name}.closure_reason IN (#{sanitized_success_reasons}))"
    end
  end
end
