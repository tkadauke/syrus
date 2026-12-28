module DataInvariants
  class Callbacks
    include Syrus::Host::Callbacks

    def self.on_tick
      return unless DataInvariants.enabled?

      Check.active.where(updated_at: ...15.minutes.ago).find_each do |check|
        check.with_lock do
          check.stop!("failed", "worker_timeout") if check.updated_at < 15.minutes.ago
        end
      end
      Scheduler.schedule_due!
    end

    def self.on_disable
      return if DataInvariants.enabled?

      Check.active.find_each(&:disable!)
    end
  end
end
