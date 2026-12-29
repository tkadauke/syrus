module DataInvariants
  class ReadQueries
    PAGE_SIZE = 20
    MAX_PAGE_SIZE = 50
    FAILURE_CODES = %w[administrator_unavailable cancelled cursor_busy database_unavailable disabled enqueue_failed
      execution_failed interrupted invalid_query limit_exceeded missing_credentials plugin_disabled pool_pressure
      rate_limited rejected replica_pressure rule_disabled rule_invalid schema_drift source_unavailable target_busy
      target_pressure worker_timeout].freeze

    def initialize(policy, arguments)
      @policy = policy
      @args = arguments
    end

    def list_data_invariant_rules
      page(:rules, @policy.rules) { |rule| rule_summary(rule) }
    end

    def read_data_invariant_rule
      rule = @policy.rules.find(@args.fetch(:rule_id))
      history = page(:versions, rule.versions.select(:id, :number, :created_at, :evaluation)) do |version|
        cursor = version.evaluation["cursor"]
        strategy = cursor["strategy"] if Hash === cursor
        { id: version.id, number: version.number, created_at: version.created_at,
          strategy: strategy.presence_in(%w[append_only updated_at]) || "full" }
      end
      history.merge(rule: rule_summary(rule).merge(
        latest_version_id: rule.versions.order(number: :desc).pick(:id),
        pending_cursor_operation: cursor_operation(rule.pending_cursor),
        invalid_reason: failure_code(rule.invalid_reason)
      ))
    end

    def list_data_invariant_checks
      page(:checks, @policy.checks.where(@args.slice(:rule_id, :rule_version_id))) { |check| check_summary(check) }
    end

    def read_data_invariant_check
      { check: check_summary(@policy.checks.find(@args.fetch(:check_id))) }
    end

    def list_data_invariant_violations
      page(:violations, episodes.where(@args.slice(:rule_id))) { |episode| violation_summary(episode) }
    end

    def read_data_invariant_violation
      episode = episodes.find(@args.fetch(:violation_id))
      occurrences = episode.occurrences.where(check_id: Check.where(rule_id: episode.rule_id, target_id: episode.target_id))
      page(:occurrences, occurrences) do |event|
        { id: event.id, check_id: event.check_id, detected_at: event.detected_at, evidence: mask(event.evidence) }
      end.merge(violation: violation_summary(episode))
    end

    def list_data_invariant_job_links
      page(:job_links, @policy.job_links.where(@args.slice(:violation_id))) do |link|
        { id: link.id, violation_id: link.violation_id, job_id: link.job_id,
          job_ref: Syrus::Host::AppPresentation.job_slug(link.job_id), created_at: link.created_at }
      end
    end

    private

    def episodes
      @policy.violations.select(:id, :rule_id, :target_id, :identity_generation, :first_detected_at,
        :last_detected_at, :detection_count, :disposition, :disposition_at, :resolved_at, :current_evidence)
    end

    def page(key, scope)
      limit = @args.fetch(:limit, PAGE_SIZE).clamp(1, MAX_PAGE_SIZE)
      scope = scope.where(id: ...@args[:before_id]) if @args[:before_id]
      records = scope.order(id: :desc).limit(limit + 1).to_a
      more = records.size > limit
      records.pop if more
      { key => records.map { |record| yield record }, next_before_id: more ? records.last.id : nil }
    end

    def rule_summary(rule)
      { id: rule.id, name: rule.name, target_id: rule.target_id, state: rule.state, severity: rule.severity,
        active_version_id: rule.active_version_id, interval_seconds: rule.interval_seconds, job_policy: rule.job_policy }
    end

    def check_summary(check)
      { id: check.id, rule_id: check.rule_id, rule_version_id: check.rule_version_id,
        state: check.state, outcome: check.outcome, trigger_kind: check.trigger_kind,
        scheduled_at: check.scheduled_at, started_at: check.started_at, finished_at: check.finished_at,
        pages_completed: check.pages_completed, rows_processed: check.rows_processed, bytes_processed: check.bytes_processed,
        violation_count: check.violation_count, failure_code: failure_code(check.failure),
        cursor: { operation: cursor_operation(check.observations&.dig("cursor")),
          lower_set: check.cursor_lower.present?, upper_set: check.cursor_upper.present?,
          checkpoint_set: check.page_checkpoint.present? } }
    end

    def failure_code(failure)
      failure && (failure["code"].presence_in(FAILURE_CODES) || "unknown")
    end

    def cursor_operation(cursor)
      cursor["operation"].presence_in(%w[resume rewind full_reset]) if Hash === cursor
    end

    def violation_summary(episode)
      { id: episode.id, rule_id: episode.rule_id, identity_generation: episode.identity_generation,
        first_detected_at: episode.first_detected_at, last_detected_at: episode.last_detected_at,
        detection_count: episode.detection_count, disposition: episode.disposition,
        disposition_at: episode.disposition_at, resolved_at: episode.resolved_at,
        evidence: mask(episode.current_evidence) }
    end

    def mask(evidence)
      evidence.first(32).to_h do |key, value|
        [ key.first(64), value.nil? ? nil : "[redacted]" ]
      end
    end
  end
end
