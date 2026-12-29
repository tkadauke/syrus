module DataInvariants
  class Callbacks
    include Syrus::Host::Callbacks

    def self.on_tick
      return unless DataInvariants.enabled?

      cutoff = 15.minutes.ago
      Check.active.where(updated_at: ...cutoff).find_each do |check|
        next if check.state == "queued" && check.scheduled_at >= cutoff

        Scheduler.retry_or_stop!(check, "failed", "worker_timeout", stale_before: cutoff)
      end
      Scheduler.schedule_due!
      Rule.where.not(pending_filing_check_id: nil).find_each { |rule| JobFiling.process(rule) }
    end

    def self.on_disable_in_transaction
      Check.disable_active!
    end
  end
end
