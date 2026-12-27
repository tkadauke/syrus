module Monitors
  # One scheduler tick: turns expired disables back on and starts the run of
  # every monitor that is due. A monitor is due when it is enabled, has a
  # current version, and its interval has passed since its last scheduled run
  # was queued (or since a due run was last skipped, so a run that stays in
  # flight is counted once per interval and not on every tick). A due monitor
  # with no run in flight gets exactly one run; one with a run in flight is
  # skipped and counted, by RunLauncher. The tick also reads the revision of
  # every target with an after-deploy monitor (DeployDetector): a changed
  # revision records a deploy event and starts those monitors.
  class Scheduler
    Tick = Data.define(:reenabled, :started, :skipped, :deploys)

    # The tick runs about once a minute but never at exactly the same offset;
    # a monitor is due this much before its interval is fully over so a tick
    # that lands a few seconds early does not push a run a whole minute late.
    DUE_SLACK = 10.seconds

    def initialize(launcher: RunLauncher.new, deploy_detector: DeployDetector.new(tracker: DeployTracker.new(launcher: launcher)))
      @launcher = launcher
      @deploy_detector = deploy_detector
    end

    def call(now: Time.current)
      reenabled = Monitor.reenable_expired!(now)
      candidates = Monitor.where(enabled: true).where.not(current_version_id: nil).includes(:target, :current_version).to_a
      queued_at = Run.where(trigger: "schedule", monitor_id: candidates.map(&:id)).group(:monitor_id).maximum(:queued_at)

      launches = candidates.filter_map { |monitor| start_if_due(monitor, anchor(monitor, queued_at[monitor.id]), now) }
      deploys = detect_deploys(now)
      Tick.new(reenabled: reenabled, started: launches.count { |launch| !launch.skipped }, skipped: launches.count(&:skipped), deploys: deploys)
    end

    # The decision for one monitor. Returns the RunLauncher::Launch, or nil
    # when the monitor is not enabled, has no version, is not due or could not
    # be launched.
    def start_if_due(monitor, anchor, now)
      return unless monitor.current_version_id && monitor.enabled?(now) && due?(monitor, anchor, now)

      outcome = @launcher.call(monitor, trigger: "schedule", now: now)
      outcome.value if outcome.ok?
    rescue StandardError => error
      Rails.logger.error("[Monitors::Scheduler] monitor #{monitor.id}: #{error.class}: #{error.message}")
      nil
    end

    def due?(monitor, anchor, now)
      anchor.nil? || now >= anchor + monitor.interval_minutes.minutes - DUE_SLACK
    end

    private

    # Deploy detection reads other systems; it must never stop the schedule.
    def detect_deploys(now)
      @deploy_detector.call(now: now).deploys
    rescue StandardError => error
      Rails.logger.error("[Monitors::Scheduler] deploy detection: #{error.class}: #{error.message}")
      0
    end

    def anchor(monitor, last_scheduled)
      [ last_scheduled, monitor.last_skipped_at ].compact.max
    end
  end
end
