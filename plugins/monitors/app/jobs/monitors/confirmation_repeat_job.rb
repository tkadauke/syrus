module Monitors
  # Repeats a failed run of a monitor to confirm the failure: queued by
  # Confirmation after 30 seconds and again after 2 minutes. The repeat runs the
  # same version as the run it repeats. A repeat that cannot start because a run
  # of the monitor is in flight is offered again a few times; after that the
  # in-flight run is the monitor's next word on it.
  class ConfirmationRepeatJob < Syrus::Host::BackgroundJob
    queue_as :control_plane

    RETRY_DELAY = 10.seconds
    MAX_ATTEMPTS = 3

    def perform(root_run_id, attempt = 1)
      root = Run.find_by(id: root_run_id)
      return unless root&.confirmation_state == "pending"

      monitor = root.monitor
      return unless monitor&.enabled? && monitor.current_version

      launched = RunLauncher.new.call(monitor, trigger: "confirmation_repeat", version: root.monitor_version, repeat_of: root)
      return if launched.ok?
      return unless launched.refusals.any? { |refusal| refusal.code == :run_in_flight } && attempt < MAX_ATTEMPTS

      self.class.set(wait: RETRY_DELAY).perform_later(root_run_id, attempt + 1)
    end
  end
end
