# Source for the immutable MySQL manifest. Run with Ruby to emit JSON on stdout.
require "json"

rules = []
waiting = "('backlog','needs_triage','triaging','blocked_by_epic','queued','implemented','approved')"
external = "('agent_cannot_proceed','ci_repair_disabled','manual_pause','no_capable_worker','provider_availability')"
clock = "UNIX_TIMESTAMP(NOW(6))"

# Changes to related records need not touch the subject. Replay the grace
# period plus one hour, then reconcile all subjects hourly regardless of age.
add = lambda do |id, key, evidence, sql, grace: {}, lock: false|
  identity = lock ? %w[work_unit_id lock_key] : [ key ]
  rule = {
    id: id, sql: sql.strip, identity_columns: identity,
    parameters: grace.map { |name, seconds| { name: name, type: "integer", value: seconds } },
    consistency: "snapshot",
    cursor: { strategy: "updated_at", columns: [ "changed_at", key ],
              overlap: 3600 + grace.values.max.to_i, reconcile_interval_seconds: 3600 },
    settings: { evidence_columns: evidence, timeout_ms: 5000, max_rows: 5000, max_bytes: 2097152 }
  }
  # Text lock keys cannot be paged by the integer keyset implementation.
  rule[:pagination] = { columns: identity, page_size: 250 } unless lock
  rules << rule
end

add.call("approval_backing", "job_id", %w[state approved_at approved_via], <<~SQL)
  SELECT j.id AS job_id, j.updated_at AS changed_at, j.state, j.approved_at, j.approved_via
  FROM jobs j
  WHERE j.state IN ('approved','landing') AND (j.approved_at IS NULL OR j.approved_via IS NULL)
SQL

add.call("leaked_lock", "lock_id", %w[state finished_at], <<~SQL, grace: { grace_seconds: 900 }, lock: true)
  SELECT l.id AS lock_id, l.updated_at AS changed_at, l.work_unit_id, l.lock_key, u.state, u.finished_at
  FROM work_unit_locks l JOIN work_units u ON u.id = l.work_unit_id
  WHERE l.released_at IS NULL AND u.state IN ('succeeded','failed','cancelled')
    AND UNIX_TIMESTAMP(COALESCE(u.finished_at,u.updated_at)) <= #{clock} - ?
SQL

add.call("landing_lane", "lock_id", %w[state workflow_id], <<~SQL, grace: { grace_seconds: 900 }, lock: true)
  SELECT l.id AS lock_id, l.updated_at AS changed_at, l.work_unit_id, l.lock_key, u.state, u.workflow_id
  FROM work_unit_locks l JOIN work_units u ON u.id = l.work_unit_id
  LEFT JOIN workflows w ON w.id = u.workflow_id
  WHERE l.released_at IS NULL AND l.lock_key LIKE 'landing:%'
    AND UNIX_TIMESTAMP(CASE
      WHEN u.state = 'blocked' AND u.blocked_reason IN #{external} THEN COALESCE(u.blocked_at,u.updated_at)
      WHEN u.state IN ('queued','running') AND w.state NOT IN ('queued','running') THEN COALESCE(w.finished_at,w.updated_at)
    END) <= #{clock} - ?
SQL

add.call("terminal_work_unit_active_locks", "work_unit_id", %w[state lock_count], <<~SQL)
  SELECT u.id AS work_unit_id, u.updated_at AS changed_at, u.state, COUNT(*) AS lock_count
  FROM work_units u JOIN work_unit_locks l ON l.work_unit_id = u.id
  WHERE u.state IN ('succeeded','failed','cancelled') AND l.released_at IS NULL
  GROUP BY u.id, u.updated_at, u.state
SQL

add.call("terminal_work_unit_active_children", "work_unit_id", %w[state child_id], <<~SQL)
  SELECT p.id AS work_unit_id, p.updated_at AS changed_at, p.state, MIN(c.id) AS child_id
  FROM work_units c JOIN work_units p ON p.id = c.parent_work_unit_id
  WHERE p.state IN ('succeeded','failed','cancelled') AND c.state IN ('queued','running','blocked')
    AND NOT (p.state = 'succeeded' AND c.kind IN ('landing_validation','merge_train_validation','job_bundle_validation'))
  GROUP BY p.id, p.updated_at, p.state
SQL

add.call("cleanup_blocked_by_active_descendants", "workflow_id", %w[state step_id], <<~SQL)
  SELECT w.id AS workflow_id, w.updated_at AS changed_at, w.state, MIN(s.id) AS step_id
  FROM workflows w JOIN steps s ON s.workflow_id = w.id LEFT JOIN runs r ON r.step_id = s.id
  WHERE w.state IN ('succeeded','failed','cancelled','blocked')
    AND (r.state IN ('queued','running') OR s.state = 'running'
      OR (s.state = 'queued' AND (w.state <> 'failed' OR
        (s.kind = 'pr_open' AND r.state = 'failed' AND w.trigger_kind IN
          ('initial','retry','checkpoint_resume','base_refresh_retry','coding_handoff','local_mode_handoff','skill')))))
  GROUP BY w.id, w.updated_at, w.state
SQL

add.call("zombie_workflow", "workflow_id", %w[state job_id], <<~SQL, grace: { idle_seconds: 7200 })
  SELECT w.id AS workflow_id, w.updated_at AS changed_at, w.state, w.job_id
  FROM workflows w LEFT JOIN steps s ON s.workflow_id = w.id LEFT JOIN runs r ON r.step_id = s.id
  LEFT JOIN work_units u ON u.workflow_id = w.id AND u.state = 'blocked' AND TRIM(u.blocked_reason) <> ''
  WHERE w.state IN ('queued','running') AND u.id IS NULL
  GROUP BY w.id, w.updated_at, w.state, w.job_id
  HAVING MAX(CASE WHEN s.state IN ('queued','running') OR r.state IN ('queued','running') THEN 1 ELSE 0 END) = 0
    AND GREATEST(UNIX_TIMESTAMP(w.updated_at), COALESCE(UNIX_TIMESTAMP(MAX(s.updated_at)),0),
      COALESCE(UNIX_TIMESTAMP(MAX(r.updated_at)),0)) <= #{clock} - ?
SQL

add.call("job_workflow_drift", "job_id", %w[workflow_id state], <<~SQL, grace: { blocked_seconds: 259200, idle_seconds: 7200 })
  SELECT j.id AS job_id, j.updated_at AS changed_at, w.id AS workflow_id, w.state
  FROM jobs j LEFT JOIN workflows w ON w.job_id = j.id
  LEFT JOIN workflows newer ON newer.job_id = j.id AND (newer.created_at,newer.id) > (w.created_at,w.id)
  LEFT JOIN workflows live ON live.job_id = j.id AND live.state IN ('queued','running')
  WHERE j.state = 'running' AND newer.id IS NULL AND live.id IS NULL
    AND UNIX_TIMESTAMP(COALESCE(w.finished_at,w.updated_at,j.updated_at)) <= #{clock} - CASE WHEN w.state = 'blocked' THEN ? ELSE ? END
SQL

add.call("failed_blocker", "job_id", %w[dependent_id failed_at], <<~SQL, grace: { min_age_seconds: 3600 })
  SELECT b.id AS job_id, b.updated_at AS changed_at, COALESCE(MIN(d.id),MIN(c.id)) AS dependent_id, MAX(w.finished_at) AS failed_at
  FROM jobs b LEFT JOIN job_dependencies e ON e.depends_on_job_id = b.id
  LEFT JOIN jobs d ON d.id = e.job_id AND d.state IN #{waiting}
  LEFT JOIN jobs c ON c.parent_job_id = b.id AND c.state IN #{waiting}
  LEFT JOIN workflows w ON w.job_id = b.id AND w.state = 'failed'
  WHERE b.state = 'failed' AND (d.id IS NOT NULL OR c.id IS NOT NULL)
  GROUP BY b.id, b.updated_at
  HAVING UNIX_TIMESTAMP(COALESCE(MAX(w.finished_at),b.updated_at)) <= #{clock} - ?
SQL

add.call("abandoned_job_blocker", "job_id", %w[closure_reason dependent_id], <<~SQL, grace: { min_age_seconds: 3600 })
  SELECT b.id AS job_id, b.updated_at AS changed_at, b.closure_reason, MIN(d.id) AS dependent_id
  FROM jobs b JOIN job_dependencies e ON e.depends_on_job_id = b.id JOIN jobs d ON d.id = e.job_id
  LEFT JOIN job_deployment_stage_statuses st ON st.job_id = b.id AND st.stage_name = e.required_deployment_stage_name
  WHERE b.state = 'closed' AND d.state IN #{waiting} AND UNIX_TIMESTAMP(b.updated_at) <= #{clock} - ?
    AND e.satisfaction_mode <> 'closed' AND (e.satisfaction_mode <> 'deployment_stage' OR st.id IS NULL)
    AND COALESCE(b.closure_reason,'') NOT IN ('pr_merged','promotion_landed','external_pr_merged','emergency_landed',
      'hotfix_sync_landed','not_needed','no_changes')
    AND (e.satisfaction_mode = 'landed' OR COALESCE(b.closure_reason,'') NOT IN
      ('investigation_reported','already_implemented','implemented_elsewhere'))
  GROUP BY b.id, b.updated_at, b.closure_reason
SQL

add.call("abandoned_epic_blocker", "epic_id", %w[dependent_id last_closed_at], <<~SQL, grace: { min_age_seconds: 3600 })
  SELECT p.id AS epic_id, p.updated_at AS changed_at, MIN(d.id) AS dependent_id, MAX(j.updated_at) AS last_closed_at
  FROM epics p JOIN job_dependencies e ON e.depends_on_epic_id = p.id JOIN jobs d ON d.id = e.job_id
  JOIN jobs j ON j.epic_id = p.id
  WHERE p.state <> 'done' AND d.state IN #{waiting}
  GROUP BY p.id, p.updated_at
  HAVING MAX(CASE WHEN j.state = 'closed' THEN 0 ELSE 1 END) = 0 AND UNIX_TIMESTAMP(MAX(j.updated_at)) <= #{clock} - ?
SQL

add.call("stranded_landing_job", "job_id", %w[work_unit_id], <<~SQL)
  SELECT j.id AS job_id, j.updated_at AS changed_at, MIN(u.id) AS work_unit_id
  FROM jobs j JOIN work_unit_members m ON m.job_id = j.id JOIN work_units u ON u.id = m.work_unit_id
  WHERE j.state = 'landing' AND u.state IN ('queued','running','blocked')
    AND u.kind IN ('auto_merge','merge_train','job_bundle','external_pr_merge')
  GROUP BY j.id, j.updated_at
  HAVING MIN(CASE WHEN u.state = 'blocked' AND u.blocked_reason IN #{external} THEN 1 ELSE 0 END) = 1
SQL

puts JSON.pretty_generate(format: 1, id: "syrus_relational", version: 1, adapter: "mysql", rules: rules)
