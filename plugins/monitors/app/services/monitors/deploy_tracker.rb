module Monitors
  # Records that a target is at a revision. The one place a deploy event is
  # created, so a revision the scheduler read and a deploy a pipeline announced
  # produce the same event and the same runs.
  #
  # An event is recorded only for a change: the revision differs from the one
  # the target was last seen at. The first revision ever read for a target is a
  # baseline, not a deploy, so detection records no event for it; an announced
  # deploy is a deploy even then.
  #
  # A recorded event starts every enabled after-deploy monitor of the target,
  # at the new revision.
  class DeployTracker
    Observation = Data.define(:event, :launches)

    def initialize(launcher: RunLauncher.new)
      @launcher = launcher
    end

    # => Result of an Observation (event nil when nothing changed).
    def call(target, revision, source:, now: Time.current)
      revision = revision.to_s.strip
      return Result.refused(Refusal.new(:revision_invalid, reason: "blank")) if revision.empty?
      return Result.refused(Refusal.new(:revision_invalid, reason: "too_long")) if revision.length > DeployEvent::REVISION_MAX_LENGTH

      event = record(target, revision, source, now)
      return Result.ok(Observation.new(event: nil, launches: [])) unless event

      Result.ok(Observation.new(event: event, launches: start_monitors(target, revision, now)))
    end

    private

    def record(target, revision, source, now)
      target.with_lock do
        previous = target.observed_revision
        target.update_columns(observed_revision: revision, observed_revision_at: now)
        next if previous == revision
        next if previous.nil? && source == "detected"

        target.deploy_events.create!(old_revision: previous, new_revision: revision, source: source, occurred_at: now)
      end
    end

    def start_monitors(target, revision, now)
      Monitor.where(target_id: target.id, after_deploy: true, enabled: true).where.not(current_version_id: nil).filter_map do |monitor|
        next unless monitor.enabled?(now)

        outcome = @launcher.call(monitor, trigger: "deploy", target_revision: revision, now: now)
        outcome.value if outcome.ok?
      end
    end
  end
end
