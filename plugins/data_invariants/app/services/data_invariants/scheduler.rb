module DataInvariants
  class Scheduler
    def self.schedule_due!
      Rule.where(enabled: true).find_in_batches do |rules|
        latest_ids = Check.where(rule_id: rules.map(&:id), trigger_kind: "scheduled")
          .group(:rule_id).select("MAX(id)")
        latest = Check.where(id: latest_ids).select(:rule_id, :created_at, :finished_at).index_by(&:rule_id)
        now = Time.current
        # This batch is only a prefilter. Recheck candidates under the rule
        # lock in case another tick scheduled them since the batch was read.
        rules.each { |rule| due!(rule) if due?(rule, latest[rule.id], now) }
      end
    end

    def self.due?(rule, last, now)
      last.nil? || (last.finished_at && last.created_at + rule.interval_seconds <= now)
    end

    def self.due!(rule)
      rule.with_lock do
        next unless rule.enabled? && DataInvariants.enabled?

        last = rule.checks.where(trigger_kind: "scheduled").last
        now = Time.current
        next unless due?(rule, last, now)

        version = rule.current_version
        next unless version

        delay = rand(0..[ 30, rule.interval_seconds / 2 ].min)
        submit!(rule, version, "scheduled", version.evaluation["author_id"], now + delay)
      end
    end

    def self.manual!(rule, user:, operation: nil, from_check_id: nil)
      rule.with_lock do
        version = rule.current_version || raise(ActiveRecord::RecordNotFound)
        submit!(rule, version, "manual", user.id, Time.current, operation, from_check_id)
      end
    end

    def self.submit!(rule, version, trigger, user_id, at, operation = nil, from = nil)
      target = Target.lock.find(rule.target_id)
      # Serialize insertion with the disable transaction's sweep of active checks.
      plugin = Syrus::Host::PluginRecords.find_by_name("data_invariants")&.lock!
      attrs = {}
      if version.evaluation.dig("cursor", "strategy")
        busy = rule.checks.active.where(rule_version_id: version.id).lock.exists?
        attrs = CursorPlan.new(version, operation, from).attributes
      elsif !operation.nil? || !from.nil?
        raise CursorPlan::Invalid
      end
      check = rule.checks.create!(target: target, rule_version: version, user_id: user_id,
        trigger_kind: trigger, scheduled_at: at, **attrs)
      return check.stop!("disabled", "disabled") unless plugin&.enabled? && rule.enabled? && DataInvariants.enabled?

      return check.stop!("skipped", "cursor_busy") if busy

      pending = Check.where(target_id: target.id, state: "queued").lock.pluck(:id)
      return check.stop!("skipped", "target_pressure") if pending.size > target.max_pending_checks

      ActiveRecord.after_all_transactions_commit { enqueue(check) }
      check
    end

    # A lost snapshot cannot be continued on another connection. Only
    # statement-consistent checks can resume across leases, once per check.
    def self.retry_or_stop!(check, status, code, stale_before: nil)
      # Disable locks the plugin before sweeping queued and running checks.
      # Take locks in that order so a retry cannot move between the sweeps.
      Check.transaction do
        plugin = Syrus::Host::PluginRecords.find_by_name("data_invariants")&.lock!
        check.lock!
        next if stale_before && check.updated_at >= stale_before

        checkpoint = check.page_checkpoint
        unless plugin&.enabled? && check.running_attempt? && checkpoint&.dig("key") && !checkpoint["retried"] &&
            check.rule_version.evaluation["consistency"] == "statement" && DataInvariants.enabled? && check.rule.enabled?
          next check.stop!(status, code)
        end

        check.update!(state: "queued", started_at: nil, scheduled_at: Time.current,
          page_checkpoint: checkpoint.merge("retried" => true))
        ActiveRecord.after_all_transactions_commit { enqueue(Check.find(check.id)) }
      end
    end

    def self.enqueue(check)
      job = CheckJob.set(wait_until: check.scheduled_at).perform_later(check.id)
      check.stop!("failed", "enqueue_failed") unless job
    rescue StandardError
      check.stop!("failed", "enqueue_failed")
    end

    private_class_method :due?, :submit!, :enqueue
  end
end
