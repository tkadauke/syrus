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

        if !DataInvariants.enabled? || !check.rule.enabled?
          check.stop!("disabled", "disabled")
          next false
        end
        target = check.target
        running = Check.where(target_id: target.id, state: Check::OCCUPIED).lock.pluck(:id)
        if running.size >= target.max_concurrent_checks
          check.stop!("skipped", "target_busy")
          next false
        end
        check.start!
      end
    end

    def execute(check)
      user = Syrus::Host::Users.where(id: check.user_id).first
      return check.stop!("unavailable", "administrator_unavailable") unless user&.admin?

      context = Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: user)
      database = check.target.database(context: context)
      pages = CheckPages.new(check, database)
      source = database.scan(pages)
      Check.transaction do
        rule = Rule.lock.find(check.rule_id)
        check.lock!
        next unless check.current_attempt?
        next check.acknowledge_stop! if check.stopping?
        next unless check.state == "running"

        if !DataInvariants.enabled? || !rule.enabled?
          check.stop!("disabled", "disabled")
        elsif !pages.complete || !source || !database.source_current?(source) || check.pages_completed.zero?
          check.stop!("unavailable", "source_unavailable")
        else
          pages.finish! if rule.current_version.id == check.rule_version_id
          check.update!(state: "completed", finished_at: Time.current)
        end
      end
    rescue Database::InvalidSql, Database::InvalidSchema
      check.stop!("failed", "invalid_query")
    rescue Database::Interrupted
      Scheduler.retry_or_stop!(check, "failed", "interrupted")
    rescue Database::Unavailable
      Scheduler.retry_or_stop!(check, "unavailable", "database_unavailable")
    rescue RuleSample::Truncated
      check.stop!("failed", "limit_exceeded")
    rescue Database::Rejected
      if DataInvariants.enabled? && check.rule.reload.enabled?
        check.stop!("failed", "rejected")
      else
        check.stop!("disabled", "disabled")
      end
    rescue StandardError
      check.stop!("failed", "execution_failed")
    end
  end
end
