module DataInvariants
  class Scheduler
    def self.schedule_due!
      Rule.where(enabled: true).find_in_batches do |rules|
        ids = rules.map(&:id)
        version_ids = rules.map(&:active_version_id)
        versions = RuleVersion.where(id: version_ids).index_by(&:rule_id)
        latest_ids = Check.where(rule_id: ids, trigger_kind: %w[scheduled reconciliation])
          .group(:rule_id, :trigger_kind).select("MAX(id)")
        latest = Check.where(id: latest_ids).select(:rule_id, :rule_version_id, :trigger_kind, :created_at, :finished_at)
          .index_by { |check| [ check.rule_id, check.trigger_kind ] }
        now = Time.current
        rules.each do |rule|
          version = versions[rule.id]
          next unless version

          if due?(rule.interval_seconds, latest[[ rule.id, "scheduled" ]], now) ||
              reconciliation_due?(version, latest[[ rule.id, "reconciliation" ]], now)
            due!(rule)
          end
        end
      end
    end

    def self.due?(interval, last, now)
      last.nil? || (last.finished_at && last.created_at + interval <= now)
    end

    def self.reconciliation_due?(version, last, now)
      interval = version.evaluation.dig("cursor", "reconcile_interval_seconds")
      interval && (last&.rule_version_id != version.id || due?(interval, last, now))
    end

    def self.due!(rule)
      rule.with_lock do
        next unless rule.enabled? && DataInvariants.enabled?

        version = rule.active_version
        next unless version&.pack_available?

        now = Time.current
        last = rule.checks.where(trigger_kind: "scheduled").last
        cadence = version.evaluation.dig("cursor", "reconcile_interval_seconds")
        full = rule.checks.where(trigger_kind: "reconciliation").last if cadence
        scheduled = due?(rule.interval_seconds, last, now)
        reconcile = reconciliation_due?(version, full, now)
        next unless scheduled || reconcile
        next if cadence && rule.checks.active.where(rule_version_id: version.id).exists?

        # Alternate when both intervals are shorter than the scheduler tick.
        if reconcile && (!scheduled || !full || (last && last.id > full.id))
          trigger = "reconciliation"
          interval = cadence
        else
          trigger = "scheduled"
          interval = rule.interval_seconds
        end

        submit!(rule, version, trigger, version.evaluation["author_id"], now, interval: interval,
          chat_session_id: version.evaluation["author_chat_id"], app: version.evaluation["app_author"])
      end
    end

    def self.manual!(rule, user:, operation: nil, from_check_id: nil, chat_session_id: nil, app: false)
      rule.with_lock do
        version = rule.active_version || rule.current_version || raise(ActiveRecord::RecordNotFound)
        submit!(rule, version, "manual", user.id, Time.current, operation, from_check_id, chat_session_id: chat_session_id, app: app)
      end
    end

    def self.submit!(rule, version, trigger, user_id, at, operation = nil, from = nil, interval: nil, chat_session_id: nil, app: false)
      target = Target.lock.find(rule.target_id)
      at += rand(0..[ target.limits.fetch("jitter_seconds"), interval / 2 ].min) if interval
      # Serialize insertion with the disable transaction's sweep of active checks.
      plugin = Syrus::Host::PluginRecords.find_by_name("data_invariants")&.lock!
      attrs = {}
      if version.evaluation.dig("cursor", "strategy")
        busy = rule.checks.active.where(rule_version_id: version.id).lock.exists?
        attrs = CursorPlan.new(version, operation, from, pending: rule.pending_cursor).attributes unless trigger == "reconciliation"
      elsif !operation.nil? || !from.nil?
        raise CursorPlan::Invalid
      end
      attrs[:runtime_usage] = { "app" => true } if app
      attrs[:runtime_usage] = { "chat_session_id" => chat_session_id } if chat_session_id
      check = rule.checks.create!(target: target, rule_version: version, user_id: user_id,
        trigger_kind: trigger, scheduled_at: at, **attrs)
      return check.stop!("disabled", "disabled") unless plugin&.enabled? && rule.enabled? && DataInvariants.enabled? && version.pack_available?

      return check.stop!("skipped", "cursor_busy") if busy

      pending = Check.where(target_id: target.id, state: "queued").lock.pluck(:id)
      return check.stop!("skipped", "target_pressure") if pending.size > target.max_pending_checks

      ActiveRecord.after_all_transactions_commit { enqueue(check) }
      check
    end

    # Keep the original queued check and cursor reservation. A duplicate
    # delivery cannot bypass the backoff or multiply pending checks.
    def self.defer!(check, code)
      Check.transaction do
        # A running check must not cross the disable sweep back into queued.
        # Admission already holds the queued check lock and never changes state.
        Syrus::Host::PluginRecords.find_by_name("data_invariants")&.lock! if check.started_at
        check.lock!
        next unless check.current_attempt?
        next check.acknowledge_stop! if check.stopping?
        next unless %w[queued running].include?(check.state)

        usage = check.runtime_usage.to_h
        count = usage.fetch("deferrals", 0)
        next check.stop!("skipped", code) if count >= RuntimeBudget::MAX_DEFERRALS

        check.update!(state: "queued", scheduled_at: Time.current + rand(30..60), started_at: nil,
          runtime_usage: usage.merge("deferrals" => count + 1), failure: { code: code })
        ActiveRecord.after_all_transactions_commit { enqueue(Check.find(check.id)) }
      end
      false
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
            check.rule_version.evaluation["consistency"] == "statement" && DataInvariants.enabled? && check.rule.enabled? && check.rule_version.pack_available?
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

    private_class_method :due?, :reconciliation_due?, :submit!, :enqueue
  end
end
