module Monitors
  # Part of every scheduler tick: reads the revision of each target that has an
  # enabled after-deploy monitor and a revision source, and hands what it read
  # to the DeployTracker, which records a deploy event for a change and starts
  # those monitors. A revision that cannot be read changes nothing; the
  # refusal carries the reason as data and is logged, never matched.
  class DeployDetector
    Detection = Data.define(:read, :unreadable, :deploys)

    def initialize(reader: RevisionReader.new, tracker: DeployTracker.new)
      @reader = reader
      @tracker = tracker
    end

    def call(now: Time.current)
      targets = watched_targets
      deploys = 0
      unreadable = 0
      targets.each do |target|
        recorded = observe(target, now)
        unreadable += 1 if recorded.nil?
        deploys += 1 if recorded
      end
      Detection.new(read: targets.size, unreadable: unreadable, deploys: deploys)
    end

    private

    def watched_targets
      ids = Monitor.where(after_deploy: true, enabled: true).where.not(current_version_id: nil).select(:target_id)
      Target.where(id: ids).where.not(revision_source: nil).to_a
    end

    # true when a deploy was recorded, false when the revision was read and
    # did not change, nil when it could not be read or recorded.
    def observe(target, now)
      read = @reader.call(target)
      unless read.ok?
        Rails.logger.warn("[Monitors::DeployDetector] target #{target.id}: revision unreadable (#{read.refusals.first.fields[:reason]})")
        return nil
      end

      tracked = @tracker.call(target, read.value, source: "detected", now: now)
      return nil unless tracked.ok?

      !tracked.value.event.nil?
    rescue StandardError => error
      Rails.logger.error("[Monitors::DeployDetector] target #{target.id}: #{error.class}: #{error.message}")
      nil
    end
  end
end
