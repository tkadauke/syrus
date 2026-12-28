module DataInvariants
  class Callbacks
    include Syrus::Host::Callbacks

    def self.on_tick
      return unless DataInvariants.enabled?

      Check.active.where(updated_at: ...15.minutes.ago).find_each do |check|
        check.with_lock do
          Scheduler.retry_or_stop!(check, "failed", "worker_timeout") if check.updated_at < 15.minutes.ago
        end
      end
      Scheduler.schedule_due!
    end

    def self.on_disable_in_transaction
      Check.disable_active!
    end
  end
end
