module DataInvariants
  class Scheduler
    def self.due!(rule)
      rule.with_lock do
        next unless rule.enabled? && DataInvariants.enabled?

        last = rule.checks.where(trigger_kind: "scheduled").last
        now = Time.current
        next if last && (last.finished_at.nil? || last.created_at + rule.interval_seconds > now)

        version = rule.current_version
        next unless version

        delay = rand(0..[ 30, rule.interval_seconds / 2 ].min)
        submit!(rule, version, "scheduled", version.evaluation["author_id"], now + delay)
      end
    end

    def self.manual!(rule, user:)
      rule.with_lock do
        version = rule.current_version || raise(ActiveRecord::RecordNotFound)
        submit!(rule, version, "manual", user.id, Time.current)
      end
    end

    def self.submit!(rule, version, trigger, user_id, at)
      target = Target.lock.find(rule.target_id)
      check = rule.checks.create!(target: target, rule_version: version, user_id: user_id,
        trigger_kind: trigger, scheduled_at: at)
      return check.stop!("disabled", "disabled") unless rule.enabled? && DataInvariants.enabled?

      pending = Check.where(target_id: target.id, state: "queued").lock.pluck(:id)
      return check.stop!("skipped", "target_pressure") if pending.size > target.max_pending_checks

      ActiveRecord.after_all_transactions_commit { enqueue(check) }
      check
    end

    def self.enqueue(check)
      job = CheckJob.set(wait_until: check.scheduled_at).perform_later(check.id)
      check.stop!("failed", "enqueue_failed") unless job
    rescue StandardError
      check.stop!("failed", "enqueue_failed")
    end

    private_class_method :submit!, :enqueue
  end
end
