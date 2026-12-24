module Monitors
  # What a finished run means for a monitor (DOC-49 sections 3 and 10).
  #
  # A failed run is repeated after 30 seconds and again after 2 minutes, both
  # counted from the failed run. A
  # repeat that passes records a flake on the monitor and nothing else. When
  # the repeats fail too the failure is confirmed: an incident is opened for
  # its fingerprint (monitor, failing step, outcome code), or the open incident
  # with that fingerprint is extended. A passing run that is not a repeat counts
  # towards closing open incidents, which close after two in a row, and a failed
  # run breaks that streak.
  #
  # Only a run that passed or failed is ever given here: an interrupted or
  # cancelled run, and a dry run, never count towards confirmation or
  # incidents. The decision reads the run's state and its typed step results,
  # never a message.
  class Confirmation
    REPEAT_DELAYS = [ 30.seconds, 2.minutes ].freeze

    def self.call(run, now: Time.current) = new.call(run, now: now)

    def call(run, now: Time.current)
      return unless counts?(run)

      run.monitor.with_lock do
        run.state == "passed" ? passed(run, now) : failed(run, now)
      end
    end

    private

    def counts?(run)
      !run.dry_run? && run.monitor_id.present? && Run::DECIDED_STATES.include?(run.state)
    end

    def repeat?(run) = run.trigger == "confirmation_repeat"

    def failed(run, now)
      return repeat_failed(run, now) if repeat?(run)

      record_failed_run(run)
      run.update_columns(confirmation_state: "pending")
      REPEAT_DELAYS.each { |delay| schedule(run, delay) }
    end

    # A failed first run breaks every open incident's streak of passes.
    def record_failed_run(run)
      Incident.opened.where(monitor_id: run.monitor_id).find_each(&:record_failure!)
    end

    def repeat_failed(run, now)
      root = pending_root(run)
      return unless root

      # Both repeats are scheduled from the failed run, so a failing repeat only
      # confirms once the last of them has been launched. A repeat that was
      # cancelled or interrupted still used up its slot, and never counts as a
      # pass or a failure.
      launched = Run.where(repeat_of_run_id: root.id, trigger: "confirmation_repeat").count
      confirm(root, run, now) if launched >= REPEAT_DELAYS.size
    end

    # The repeats failed too: open the incident for this failure or extend the
    # one that is open.
    def confirm(root, run, now)
      failing = run.step_results.where(phase: "steps").detect(&:failing?)
      return unless failing

      fingerprint = Incident.fingerprint_for(failing.step_id, failing.outcome)
      root.update_columns(confirmation_state: "confirmed")
      open_or_extend(run, failing, fingerprint, now)
    end

    def open_or_extend(run, failing, fingerprint, now)
      existing = Incident.open_with(run.monitor, fingerprint)
      return existing.extend_with!(run, now: now) if existing

      Incident.transaction(requires_new: true) do
        Incident.create!(
          monitor: run.monitor, fingerprint: fingerprint, step_id: failing.step_id, outcome_code: failing.outcome,
          first_run: run, last_run: run, opened_at: now, last_failure_at: now
        )
      end
    rescue ActiveRecord::RecordNotUnique
      Incident.open_with(run.monitor, fingerprint)&.extend_with!(run, now: now)
    end

    def passed(run, now)
      return record_flake(run, now) if repeat?(run)

      Incident.opened.where(monitor_id: run.monitor_id).find_each { |incident| incident.record_pass!(now: now) }
    end

    # A repeat passed: the failure it repeated was a flake. Nothing else
    # changes: no incident, no alert, and the pass is not one towards closing.
    def record_flake(run, now)
      root = pending_root(run)
      return unless root

      root.update_columns(confirmation_state: "flake")
      Monitor.where(id: run.monitor_id).update_all([ "flake_count = flake_count + 1, last_flake_at = ?", now ])
    end

    # The first failed run of a confirmation that is still waiting for its repeats.
    def pending_root(run)
      root = run.repeat_of_run
      root if root && root.confirmation_state == "pending"
    end

    def schedule(root, delay)
      ConfirmationRepeatJob.set(wait: delay).perform_later(root.id)
    end
  end
end
