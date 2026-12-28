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
        running = Check.where(target_id: target.id, state: %w[running cancelling]).lock.pluck(:id)
        if running.size >= target.max_concurrent_checks
          check.stop!("skipped", "target_busy")
          next false
        end
        check.update!(state: "running", started_at: Time.current)
      end
    end

    def execute(check)
      user = Syrus::Host::Users.where(id: check.user_id).first
      return check.stop!("unavailable", "administrator_unavailable") unless user&.admin?

      context = Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: user)
      database = check.target.database(context: context)
      source = database.scan(CheckPages.new(check, database))
      check.with_lock do
        next check.stop!("cancelled", "cancelled") if check.state == "cancelling"
        next unless check.state == "running"

        if !DataInvariants.enabled? || !check.rule.enabled?
          check.stop!("disabled", "disabled")
        elsif !source || !database.source_current?(source) || check.pages_completed.zero?
          check.stop!("unavailable", "source_unavailable")
        else
          check.update!(state: "completed", finished_at: Time.current)
        end
      end
    rescue Database::InvalidSql, Database::InvalidSchema
      check.stop!("failed", "invalid_query")
    rescue Database::Interrupted
      check.stop!("failed", "interrupted")
    rescue Database::Unavailable
      check.stop!("unavailable", "database_unavailable")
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
