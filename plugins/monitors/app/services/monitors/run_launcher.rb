module Monitors
  # Queues a run of a monitor. At most one run of a monitor is in flight: a
  # run that is due while another is in flight is skipped, and the skip is
  # counted on the monitor when the run was due on its own (a schedule or a
  # deploy). A run someone asked for is refused with the run in the way.
  class RunLauncher
    Launch = Data.define(:run, :skipped)

    COUNTED_TRIGGERS = %w[schedule deploy].freeze
    # A dry run is not a run of a monitor: see #dry_run.
    LAUNCH_TRIGGERS = (Run::TRIGGERS - %w[dry_run]).freeze

    def call(monitor, trigger:, version: nil, repeat_of: nil, target_revision: nil, now: Time.current)
      trigger = trigger.to_s
      return Result.refused(Refusal.new(:run_trigger_invalid, trigger: trigger)) unless LAUNCH_TRIGGERS.include?(trigger)

      version ||= monitor.current_version
      return Result.refused(Refusal.new(:monitor_has_no_version)) if version.nil?

      in_the_way = Run.in_flight.find_by(monitor_id: monitor.id)
      return collision(monitor, trigger, in_the_way, now) if in_the_way

      run = create_run(monitor, version, trigger, repeat_of, target_revision, now)
      return collision(monitor, trigger, Run.in_flight.find_by(monitor_id: monitor.id), now) if run.nil?

      ExecuteRunJob.perform_later(run.id)
      Result.ok(Launch.new(run: run, skipped: false))
    end

    # The refusal #call would return for this request, without queueing a run:
    # an ok Result when it would start one.
    def check(monitor, trigger:)
      trigger = trigger.to_s
      return Result.refused(Refusal.new(:run_trigger_invalid, trigger: trigger)) unless LAUNCH_TRIGGERS.include?(trigger)
      return Result.refused(Refusal.new(:monitor_has_no_version)) if monitor.current_version.nil?

      in_the_way = Run.in_flight.find_by(monitor_id: monitor.id)
      in_the_way ? Result.refused(Refusal.new(:run_in_flight, run_id: in_the_way.id)) : Result.ok(monitor)
    end

    # Queues a dry run: an unsaved definition executed against a target. It
    # belongs to no monitor and no version, takes no monitor's in-flight slot,
    # and stays out of history and incidents.
    def dry_run(target:, definition:, now: Time.current)
      run = Run.create!(
        trigger: "dry_run", target: target, dry_run_definition: definition, definition_digest: DefinitionDigest.of(definition),
        required_capabilities: RunCapabilities.required_for(MonitorVersion.new(definition: definition), now: now), queued_at: now
      )
      ExecuteRunJob.perform_later(run.id)
      Result.ok(run)
    end

    private

    # The unique in-flight index settles a race between two launchers.
    def create_run(monitor, version, trigger, repeat_of, target_revision, now)
      Run.transaction(requires_new: true) do
        Run.create!(
          monitor: monitor, monitor_version: version, trigger: trigger, repeat_of_run: repeat_of,
          target_revision: target_revision, required_capabilities: RunCapabilities.required_for(version, now: now),
          queued_at: now
        )
      end
    rescue ActiveRecord::RecordNotUnique
      nil
    end

    def collision(monitor, trigger, run, now)
      return Result.refused(Refusal.new(:run_in_flight, run_id: run&.id)) unless COUNTED_TRIGGERS.include?(trigger)

      Monitor.where(id: monitor.id).update_all([ "skipped_runs_count = skipped_runs_count + 1, last_skipped_at = ?", now ])
      Result.ok(Launch.new(run: run, skipped: true))
    end
  end
end
