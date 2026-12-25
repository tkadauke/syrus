class WorkflowPhaseAdmissionJob < ApplicationJob
  queue_as :control_plane

  DEDUPE_TTL_BUFFER = 30.seconds
  MIN_DEDUPE_TTL = 30.seconds
  LOCK_RETRY_ERRORS = [
    ActiveRecord::Deadlocked,
    ActiveRecord::LockWaitTimeout
  ].freeze
  LOCK_RETRY_ATTEMPTS = 3
  LOCK_RETRY_DELAY = 5.seconds

  discard_on ActiveRecord::RecordNotFound

  def self.enqueue_once(workflow_id, step_id = nil, wait: nil, wait_until: nil, priority: nil, force: false)
    return false if workflow_id.blank?

    if !force && duplicate_suppressed?(workflow_id, step_id, wait: wait, wait_until: wait_until)
      return false
    end

    options = {}
    options[:priority] = priority if priority.present?
    options[:wait_until] = wait_until if wait_until.present?
    options[:wait] = wait if wait.present? && wait_until.blank?
    scheduler = options.any? ? set(**options) : self
    args = step_id.present? ? [ workflow_id, step_id ] : [ workflow_id ]
    scheduler.perform_later(*args)
    true
  end

  def perform(workflow_id, step_id = nil)
    self.class.release_dedupe(workflow_id, step_id)

    attempts = 0
    begin
      WorkUnits::DeferredPhaseResume.call(workflow_id, step_id)
    rescue *LOCK_RETRY_ERRORS => e
      attempts += 1
      if attempts <= LOCK_RETRY_ATTEMPTS
        Rails.logger.warn(
          "[WorkflowPhaseAdmissionJob] lock conflict (#{e.class}); " \
          "retrying attempt #{attempts}/#{LOCK_RETRY_ATTEMPTS}"
        )
        sleep(0.05 * attempts) unless Rails.env.test?
        retry
      end

      Rails.logger.warn(
        "[WorkflowPhaseAdmissionJob] lock conflict persisted (#{e.class}); " \
        "queueing phase admission retry"
      )
      self.class.enqueue_once(
        workflow_id,
        step_id,
        wait: LOCK_RETRY_DELAY,
        force: true
      )
      nil
    end
  end

  def self.release_dedupe(workflow_id, step_id)
    Rails.cache.delete(dedupe_key(workflow_id, step_id))
  rescue StandardError => e
    Rails.logger.warn("[WorkflowPhaseAdmissionJob] dedupe release unavailable: #{e.class}: #{e.message}")
  end

  # Suppresses a request only when an admission check already queued runs no
  # later than it would. A delayed recheck (a provider hold's retry time, hours
  # out) used to hold the key for its whole delay, so every wakeup in between
  # -- the provider recovering, an operator nudge -- was silently dropped and
  # the workflow sat out the rest of the stale hold.
  def self.duplicate_suppressed?(workflow_id, step_id, wait:, wait_until:)
    key = dedupe_key(workflow_id, step_id)
    run_at = requested_run_at(wait: wait, wait_until: wait_until)
    pending_run_at = Rails.cache.read(key)
    return true if pending_run_at.is_a?(Numeric) && pending_run_at <= run_at.to_f

    Rails.cache.write(key, run_at.to_f, expires_in: dedupe_ttl(wait: wait, wait_until: wait_until))
    false
  rescue StandardError => e
    Rails.logger.warn("[WorkflowPhaseAdmissionJob] dedupe unavailable: #{e.class}: #{e.message}")
    false
  end

  def self.requested_run_at(wait:, wait_until:)
    return wait_until if wait_until.present?
    return Time.current + wait if wait.present?

    Time.current
  end
  private_class_method :requested_run_at
  private_class_method :duplicate_suppressed?

  def self.dedupe_key(workflow_id, step_id)
    "workflow_phase_admission:v1:#{workflow_id}:#{step_id.presence || 'workflow'}"
  end
  private_class_method :dedupe_key

  def self.dedupe_ttl(wait:, wait_until:)
    delay = if wait_until.present?
      wait_until - Time.current
    elsif wait.present?
      wait
    else
      0.seconds
    end

    [ delay.to_f.seconds + DEDUPE_TTL_BUFFER, MIN_DEDUPE_TTL ].max
  end
  private_class_method :dedupe_ttl
end
