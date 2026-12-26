module Monitors
  # The recurring tick, about once a minute: starts the runs that are due and
  # turns expired disables back on. The retention purge rides on the same tick
  # but only runs once an hour.
  class SchedulerTickJob < Syrus::Host::BackgroundJob
    include SkipIfPending

    queue_as :control_plane

    PURGE_EVERY = 1.hour
    PURGE_CACHE_KEY = "monitors:retention_purge"

    def perform
      Interruption.sweep!
      Scheduler.new.call
      PurgeRetentionJob.perform_later if purge_due?
    end

    private

    def purge_due?
      Rails.cache.write(PURGE_CACHE_KEY, true, expires_in: PURGE_EVERY, unless_exist: true)
    end
  end
end
