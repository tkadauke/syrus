module Monitors
  # Deletes artifacts and step results older than the instance's retention
  # settings.
  class PurgeRetentionJob < Syrus::Host::BackgroundJob
    include SkipIfPending

    queue_as :cleanup

    def perform = Retention.new.call
  end
end
