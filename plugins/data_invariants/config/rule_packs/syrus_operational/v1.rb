# Emit one immutable release for each dialect from the same predicates.
require "json"
require "digest"

module OperationalPack
  class Mysql
    def id = "syrus_operational"
    def adapter = "mysql"
    def now = "UTC_TIMESTAMP(6)"
    def ago = "TIMESTAMPADD(SECOND, 0 - ?, #{now})"
    def text(value) = "CAST(#{value} AS CHAR)"
    def path(value) = "CAST(#{value} AS CHAR(21000))"

    def field(value, *keys)
      "NULLIF(JSON_UNQUOTE(JSON_EXTRACT(#{value}, '$.#{keys.join(".")}')), 'null')"
    end
  end

  class Postgresql
    def id = "syrus_operational_postgresql"
    def adapter = "postgresql"
    def now = "TIMEZONE('UTC', NOW())"
    def ago = "#{now} - ? * INTERVAL '1 second'"
    def text(value) = "CAST(#{value} AS TEXT)"
    def path(value) = text(value)

    def field(value, *keys)
      "JSON_EXTRACT_PATH_TEXT(CAST(#{value} AS JSON), '#{keys.join("', '")}')"
    end
  end

  # Versioned lookups checked against the policy registries and coverage files.
  AGENTIC = %w[
    implement run_skill investigate unland_conflict submit_report adversarial_review security_review summarize
    test_plan post_implementation_review respond summarize_amend refresh_job_metadata push_agent_rebase
    stack_base_agent_rebase analyze_and_fix agent_rebase promotion_repair hotfix_sync_repair stack_agent_rebase
    landing_fix coding_handoff_fix local_mode_handoff_fix merge_train_build merge_train_reconcile merge_train_agent
    merge_train_agent_rebase manual manual_agentic_run review_plan visual_review visual_diff
  ].freeze
  LANDING = %w[job_bundle_validation merge_train_validation job_bundle merge_train external_pr_merge landing_validation auto_merge].freeze
  OUTAGES = %w[github_api_transient provider_transient prepare_network_transient].freeze
  NEVER = {
    "active_work_unit_terminal_workflow_locks" => "active-unit-terminal-workflow-locks",
    "active_work_unit_without_workflow" => "active-unit-without-workflow",
    "closed_job_requested_work_intent" => "closed-job-open-intent",
    "terminal_work_unit_active_children" => "terminal-parent-active-children",
    "terminal_work_unit_active_locks" => "terminal-unit-holds-locks",
    "urgent_blocked_landing_slot" => "urgent-blocked-landing-slot"
  }.freeze

  def self.manifest(dialect)
    rules = []
    add = lambda do |id, identity, evidence, sql, **parameters|
      rules << {
        id: id, identity_columns: identity, sql: sql.strip, consistency: "snapshot",
        parameters: parameters.map { |name, value| { name: name, type: "integer", value: value } },
        settings: { evidence_columns: evidence, timeout_ms: 5000, max_rows: 5000, max_bytes: 2097152 }
      }
    end
    now = dialect.now
    ago = dialect.ago

    # Removing young nodes before taking transitive closure enforces the
    # youngest member's grace. UNION deduplicates pairs even on cyclic paths.
    add.call("wait_cycles", %w[cycle], %w[work_unit_id member_count], <<~SQL, grace_seconds: 900)
      WITH RECURSIVE blocked AS (
        SELECT u.id, u.workflow_id,
          CASE WHEN u.blocked_reason = 'active_work_lock' THEN #{dialect.field("u.blocked_details", "workflow_id")}
          ELSE COALESCE(NULLIF(TRIM(#{dialect.field("u.blocked_details", "blocking_workflow_id")}), ''),
            #{dialect.field("a.value", "blocking_workflow_id")}) END AS waits_on
        FROM work_units u JOIN workflows w ON w.id = u.workflow_id
        LEFT JOIN workflow_artifact_values a ON a.workflow_id = w.id AND a.key = 'start_blocked_details'
        WHERE u.state = 'blocked' AND COALESCE(u.blocked_at,u.updated_at) <= #{ago}
      ), edges AS (
        SELECT b.id AS src, t.id AS dst FROM blocked b JOIN blocked t
          ON #{dialect.text("t.workflow_id")} = b.waits_on AND b.id <> t.id
      ), reach AS (
        SELECT src, dst FROM edges
        UNION
        SELECT r.src, e.dst FROM reach r JOIN edges e ON e.src = r.dst
      ), members AS (
        SELECT r.src AS member_id, MIN(r.dst) AS root_id FROM reach r
        JOIN reach back_path ON back_path.src = r.dst AND back_path.dst = r.src
        GROUP BY r.src
      ), ordered_members AS (
        SELECT root_id, member_id, LEAD(member_id) OVER (PARTITION BY root_id ORDER BY member_id) AS next_id
        FROM members
      ), paths AS (
        SELECT root_id, next_id, #{dialect.path("CONCAT('cycle:',member_id)")} AS cycle, 1 AS member_count
        FROM ordered_members WHERE member_id = root_id
        UNION ALL
        SELECT p.root_id, m.next_id, CONCAT(p.cycle,'-',m.member_id), p.member_count + 1
        FROM paths p JOIN ordered_members m ON m.member_id = p.next_id
      )
      SELECT cycle, root_id AS work_unit_id, member_count FROM paths WHERE next_id IS NULL
    SQL

    # Count the busiest shard of each workflow, then sum across workflows.
    add.call("retry_storms", %w[job_id step_kind fingerprint], %w[attempts first_failure last_failure], <<~SQL, window_seconds: 3600, lookback_seconds: 10800, horizon_seconds: 7200, max_failures: 5, outage_max_failures: 30)
      WITH failures AS (
        SELECT r.job_id, s.kind AS step_kind, s.workflow_id, s.id AS step_id, r.finished_at,
          CASE WHEN d.id IS NOT NULL THEN d.failure_fingerprint_v1
               WHEN c.id IS NOT NULL THEN c.failure_fingerprint_v1 ELSE 'c5f9c53cd9ca43f5' END AS fingerprint,
          CASE WHEN c.classification IN ('#{OUTAGES.join("','")}') THEN 1 ELSE 0 END AS outage,
          CASE WHEN r.finished_at >= #{ago} THEN 1 ELSE 0 END AS recent
        FROM runs r JOIN steps s ON s.id = r.step_id JOIN jobs j ON j.id = r.job_id
        LEFT JOIN run_diagnostics d ON d.run_id = r.id
        LEFT JOIN run_failure_classifications c ON c.run_id = r.id
        WHERE r.state = 'failed' AND r.finished_at BETWEEN #{ago} AND #{now}
      ), shards AS (
        SELECT job_id, step_kind, fingerprint, workflow_id, step_id, SUM(recent) AS attempts,
          MIN(CASE WHEN recent = 1 THEN finished_at END) AS first_failure,
          MAX(CASE WHEN recent = 1 THEN finished_at END) AS last_failure,
          MIN(CASE WHEN recent = 1 THEN outage END) AS outage,
          MAX(CASE WHEN finished_at <= #{ago} THEN 1 ELSE 0 END) AS earlier
        FROM failures WHERE fingerprint IS NOT NULL GROUP BY job_id, step_kind, fingerprint, workflow_id, step_id
      ), rounds AS (
        SELECT job_id, step_kind, fingerprint, workflow_id, MAX(attempts) AS attempts,
          MIN(first_failure) AS first_failure, MAX(last_failure) AS last_failure, MIN(outage) AS outage, MAX(earlier) AS earlier
        FROM shards GROUP BY job_id, step_kind, fingerprint, workflow_id
      )
      SELECT job_id, step_kind, fingerprint, SUM(attempts) AS attempts,
        MIN(first_failure) AS first_failure, MAX(last_failure) AS last_failure
      FROM rounds GROUP BY job_id, step_kind, fingerprint
      HAVING SUM(attempts) > ? AND (MIN(outage) = 0 OR MAX(earlier) = 1 OR SUM(attempts) > ?)
    SQL

    add.call("provider_outages", %w[agent_provider], %w[failures start_failures first_failure], <<~SQL, window_seconds: 2592000, max_failures: 5, duration_seconds: 3600, max_start_failures: 2)
      WITH outcomes AS (
        SELECT r.id, r.agent_provider, r.state, r.finished_at,
          MAX(CASE WHEN r.state = 'succeeded' THEN r.finished_at END) OVER (PARTITION BY r.agent_provider) AS last_success
        FROM runs r JOIN steps s ON s.id = r.step_id
        WHERE r.finished_at BETWEEN #{ago} AND #{now} AND r.state IN ('failed','succeeded')
          AND r.agent_provider <> '' AND s.kind IN ('#{AGENTIC.join("','")}')
      ), failures AS (
        SELECT o.agent_provider, o.finished_at, COALESCE(NULLIF(TRIM(d.problem_code),''),c.classification,'') AS code
        FROM outcomes o LEFT JOIN run_diagnostics d ON d.run_id = o.id
        LEFT JOIN run_failure_classifications c ON c.run_id = o.id
        WHERE o.state = 'failed' AND (o.last_success IS NULL OR o.finished_at > o.last_success)
      )
      SELECT agent_provider, COUNT(*) AS failures, SUM(CASE WHEN code = 'agent_start_failed' THEN 1 ELSE 0 END) AS start_failures,
        MIN(finished_at) AS first_failure
      FROM failures WHERE code NOT IN ('provider_usage_limit','rate_limited') GROUP BY agent_provider
      HAVING (COUNT(*) >= ? AND MIN(finished_at) <= #{ago}) OR SUM(CASE WHEN code = 'agent_start_failed' THEN 1 ELSE 0 END) >= ?
    SQL

    # Retain the original slot and all higher lane keys even after a
    # concurrency reduction. Only current lock ownership consumes capacity.
    prefix = "CONCAT('landing:repository:',j.repository_id)"
    suffix = "SUBSTRING(j.landing_queue_lock_key, CHAR_LENGTH(#{prefix}) + 1)"
    keys = [ "COALESCE(j.landing_queue_lock_key,#{prefix})" ] + (2..5).map do |lane|
      "CONCAT(#{prefix},':lane:#{lane}',COALESCE(#{suffix},''))"
    end
    add.call("landing_progress", %w[job_id], %w[state last_progress], <<~SQL, idle_seconds: 7200)
      WITH candidates AS (
        SELECT j.id, j.state, j.approved_at FROM jobs j JOIN repositories repo ON repo.id = j.repository_id
        WHERE j.state IN ('approved','landing') AND NOT j.manual_paused
          AND COALESCE(j.needs_attention_reason,'') NOT IN ('upstream_pr_changes_requested','unapplied_chat_feedback')
          AND COALESCE(#{dialect.text("j.landing_queue_blocked_reason")},'') IN ('','{}','[]','null','""','false')
          AND COALESCE(#{dialect.text("j.landing_queue_blocker_job_ids")},'[]') IN ('[]','null')
          AND COALESCE(#{dialect.text("j.landing_queue_waiting_job_ids")},'[]') IN ('[]','null')
          AND NOT EXISTS (SELECT 1 FROM runs r WHERE r.job_id = j.id AND r.state IN ('queued','running'))
          AND NOT EXISTS (SELECT 1 FROM work_intents i WHERE i.scope_type = 'job' AND i.scope_id = j.id
            AND i.state = 'waiting' AND i.wait_reason IS NOT NULL)
          AND NOT EXISTS (SELECT 1 FROM work_units u WHERE u.state IN ('queued','running','blocked')
            AND ((u.scope_type = 'epic' AND u.scope_id = j.epic_id) OR EXISTS
              (SELECT 1 FROM work_unit_members m WHERE m.work_unit_id = u.id AND m.job_id = j.id)))
          AND (j.state <> 'approved' OR (SELECT COUNT(DISTINCT l.lock_key)
            FROM work_unit_locks l JOIN work_units u ON u.id = l.work_unit_id
            WHERE l.released_at IS NULL AND u.state IN ('queued','running','blocked')
              AND u.kind IN ('#{LANDING.join("','")}') AND l.lock_key IN (#{keys.join(", ")})
          ) < repo.landing_concurrency)
      ), progress AS (
        SELECT id AS job_id, approved_at AS stamp FROM candidates
        UNION ALL SELECT c.id, r.updated_at FROM candidates c JOIN runs r ON r.job_id = c.id
        UNION ALL SELECT c.id, w.updated_at FROM candidates c JOIN workflows w ON w.job_id = c.id
        UNION ALL SELECT c.id, u.updated_at FROM candidates c JOIN work_unit_members m ON m.job_id = c.id
          JOIN work_units u ON u.id = m.work_unit_id
      )
      SELECT c.id AS job_id, c.state, MAX(p.stamp) AS last_progress FROM candidates c JOIN progress p ON p.job_id = c.id
      GROUP BY c.id, c.state HAVING MAX(p.stamp) <= #{ago}
    SQL

    # Climb to each member's root, then descend only through open PRs.
    add.call("paused_rebase_holds", %w[work_unit_id], %w[held_count held_job_id], <<~SQL, min_age_seconds: 3600)
      WITH RECURSIVE paused AS (
        SELECT u.id, w.job_id FROM work_units u JOIN workflows w ON w.id = u.workflow_id
        WHERE u.state = 'blocked' AND u.blocked_reason = 'manual_pause' AND u.kind IN ('rebase','stack_rebase')
          AND COALESCE(u.blocked_at,u.updated_at) <= #{ago}
      ), seeds AS (
        SELECT id AS unit_id, job_id FROM paused
        UNION SELECT p.id, m.job_id FROM paused p JOIN work_unit_members m ON m.work_unit_id = p.id
      ), links AS (
        SELECT c.id AS child_id, p.id AS parent_id FROM jobs c JOIN jobs p ON p.id = c.parent_job_id
        WHERE c.epic_id = p.epic_id OR (c.epic_id IS NULL AND p.epic_id IS NULL)
          OR (c.repository_id = p.repository_id AND EXISTS (
            SELECT 1 FROM epic_dependencies d JOIN epics a ON a.id = d.epic_id JOIN epics b ON b.id = d.depends_on_epic_id
            WHERE a.id = c.epic_id AND b.id = p.epic_id AND b.state <> 'done'
              AND a.epic_dependency_policy = 'linear' AND b.epic_dependency_policy = 'linear')
            AND EXISTS (SELECT 1 FROM features f WHERE f.slug = 'early_epic_dependency_execution' AND f.enabled
              AND (NOT f.experimental OR EXISTS (SELECT 1 FROM app_settings WHERE singleton_key = 1 AND beta_mode_enabled))))
      ), ancestors AS (
        SELECT unit_id, job_id FROM seeds
        UNION SELECT a.unit_id, l.parent_id FROM ancestors a JOIN links l ON l.child_id = a.job_id
      ), stack_jobs AS (
        SELECT a.unit_id, a.job_id FROM ancestors a LEFT JOIN links l ON l.child_id = a.job_id WHERE l.child_id IS NULL
        UNION SELECT s.unit_id, c.id FROM stack_jobs s JOIN links l ON l.parent_id = s.job_id JOIN jobs c ON c.id = l.child_id
          WHERE c.state <> 'closed' AND TRIM(c.branch_name) <> '' AND (c.pr_number IS NOT NULL OR c.external_pr_number IS NOT NULL)
      )
      SELECT s.unit_id AS work_unit_id, COUNT(*) AS held_count, MIN(j.id) AS held_job_id
      FROM stack_jobs s JOIN jobs j ON j.id = s.job_id WHERE j.state IN ('approved','landing') GROUP BY s.unit_id
    SQL

    watched = NEVER.map { |kind, item| "SELECT '#{kind}' AS issue_kind, '#{item}' AS item_id" }
    add.call("proved_unreachable", %w[item_id issue_kind], %w[sightings last_seen], <<~SQL, window_seconds: 86400)
      WITH watched AS (
        #{watched.join("\n  UNION ALL ")}
      )
      SELECT w.item_id, w.issue_kind, COUNT(*) AS sightings, MAX(e.occurred_at) AS last_seen
      FROM watched w JOIN work_engine_reconciler_activity_events e ON e.issue_kind = w.issue_kind
      WHERE e.occurred_at BETWEEN #{ago} AND #{now} GROUP BY w.item_id, w.issue_kind
    SQL

    JSON.pretty_generate(format: 1, id: dialect.id, version: 1, adapter: dialect.adapter, rules: rules) + "\n"
  end
end

if $PROGRAM_NAME == __FILE__
  [ OperationalPack::Mysql.new, OperationalPack::Postgresql.new ].each do |dialect|
    path = File.expand_path("../#{dialect.id}/v1.json", __dir__)
    File.write(path, OperationalPack.manifest(dialect))
    File.write("#{path}.sha256", Digest::SHA256.file(path).hexdigest + "\n")
  end
end
