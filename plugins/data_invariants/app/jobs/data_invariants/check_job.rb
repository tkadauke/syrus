module DataInvariants
  class CheckJob < Syrus::Host::BackgroundJob
    queue_as :plugin_data_invariants_maintenance

    def perform(id)
      check = Check.find_by(id: id)
      return unless check && claim(check)

      execute(check)
    end

    private

    # Serialize admission on the target, never hold that lock over remote I/O.
    def claim(check)
      check.target.with_lock do
        check.lock!
        next false unless check.state == "queued"

        if !DataInvariants.enabled? || !check.rule_version.pack_available? || !check.rule.enabled?
          check.stop!("disabled", "disabled")
          next false
        end
        next false if check.failure && check.scheduled_at.future?

        target = check.target
        running = Check.where(target_id: target.id, state: Check::OCCUPIED).lock.pluck(:id)
        if running.size >= target.max_concurrent_checks
          next Scheduler.defer!(check, "target_busy")
        end
        if Check.connection_pool.stat.fetch(:waiting).positive?
          next Scheduler.defer!(check, "pool_pressure")
        end
        rate = target.limits.fetch("starts_per_minute")
        starts = Check.where(target_id: target.id, first_started_at: 1.minute.ago..)
        if !check.first_started_at && starts.lock.limit(rate).pluck(:id).size >= rate
          next Scheduler.defer!(check, "rate_limited")
        end
        check.start!
      end
    end

    def execute(check)
      context = ActionPolicy.execution_context(check.target, user_id: check.user_id,
        app: check.runtime_usage&.fetch("app", false), chat_id: check.runtime_usage&.fetch("chat_session_id", nil))
      return check.stop!("unavailable", "administrator_unavailable") unless context
      return invalidate(check, "missing_credentials") unless check.target.credential_available?

      database = check.target.database(context: context)
      pages = CheckPages.new(check, database)
      begin
        source = database.scan(pages)
      ensure
        pages.budget.save! if check.running_attempt?
      end
      pending = nil
      Check.transaction do
        rule = Rule.lock.find(check.rule_id)
        check.lock!
        next unless check.current_attempt?
        next check.acknowledge_stop! if check.stopping?
        next unless check.state == "running"

        if !DataInvariants.enabled? || !check.rule_version.pack_available? || !rule.enabled? || rule.active_version_id != check.rule_version_id
          check.stop!("disabled", "disabled")
        elsif !pages.complete || !source || !database.source_current?(source) || check.pages_completed.zero?
          check.stop!("unavailable", "source_unavailable")
        else
          pages.budget.guard!(poll: false)
          pages.finish!
          pages.budget.guard!(poll: false)
          rule.update!(pending_cursor: nil) if rule.pending_cursor && !check.reconciliation?
          check.update!(state: "completed", finished_at: Time.current)
          if rule.job_settings&.key?("repository_id")
            rule.update_column(:pending_filing_check_id, check.id)
            pending = rule
          end
        end
      end
      JobFiling.process(pending) if pending
    rescue RuntimeBudget::Pressure
      Scheduler.defer!(check, "replica_pressure")
    rescue RuleSample::Truncated
      check.with_lock do
        check.update!(runtime_usage: check.runtime_usage.to_h.merge("truncated" => true)) if check.running_attempt?
        check.stop!("failed", "limit_exceeded")
      end
    rescue RuntimeBudget::Exhausted
      check.stop!("failed", "limit_exceeded")
    rescue Database::InvalidSql
      invalidate(check, "invalid_query")
    rescue Database::InvalidSchema, RuleSample::Invalid
      invalidate(check, "schema_drift")
    rescue RuleDefinition::Invalid
      invalidate(check, "invalid_query", "rejected")
    rescue Database::Interrupted
      Scheduler.retry_or_stop!(check, "failed", "interrupted")
    rescue Database::Unavailable
      return invalidate(check, "missing_credentials") unless check.target.credential_available?

      Scheduler.retry_or_stop!(check, "unavailable", "database_unavailable")
    rescue Database::Rejected
      if DataInvariants.enabled? && check.rule.reload.enabled? && check.rule_version.pack_available?
        check.stop!("failed", "rejected")
      else
        check.stop!("disabled", "disabled")
      end
    rescue StandardError
      check.stop!("failed", "execution_failed")
    end

    def invalidate(check, reason, failure = reason)
      Rule.transaction do
        rule = Rule.lock.find(check.rule_id)
        check.lock!
        next check.acknowledge_stop! if check.stopping?
        next unless check.running_attempt?

        check.stop!("failed", failure)
        RuleActivation.invalidate!(rule, check.rule_version_id, reason)
      end
    end
  end
end
