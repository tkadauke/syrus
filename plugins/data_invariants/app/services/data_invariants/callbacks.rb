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
      Rule.where(enabled: true).find_each { |rule| Scheduler.due!(rule) }
    end

    def self.on_disable
      return if DataInvariants.enabled?

      Check.active.find_each { |check| check.stop!("disabled", "plugin_disabled") }
    end
  end
end
