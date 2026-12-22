class PollScheduledTasksJob < PluginJob
  plugin :scheduled_tasks
  queue_as :polling
  include SkipIfPending

  # Raised when a poll-wide database phase keeps failing after bounded
  # retries. It is re-raised (never swallowed) so the poll is recorded as
  # failed; the next minute's poll fires whatever is still due.
  class ScanFailed < StandardError; end

  # MySQL ER_OUT_OF_SORTMEMORY, surfaced as a generic StatementInvalid.
  SORT_MEMORY_ERROR_NUMBER = 1038
  BATCH_SIZE = 200
  MAX_ATTEMPTS = 3
  RETRY_BASE_DELAY = 0.2

  # Recurring scheduler for ScheduledTask. Runs every minute, scans
  # alive+active tasks, hands the ones whose next scheduled time has
  # arrived to a per-task job. ScheduledTasks::Fire then applies the
  # pr_pileup_policy, spawns the cron Job, and stamps last_fired_at. Keeping
  # that work out of this scanner prevents a burst of schedules from holding
  # one of the small polling pool's threads for the whole burst.
  #
  # The scan is deliberately join-free and sort-free: tasks are read in
  # bounded primary-key-cursor pages, then repository/user eligibility is
  # checked per page against small id sets. Every database
  # phase is read-only, so it can be retried safely; firing is never retried
  # here and stays idempotent through Fire's own due check.
  def perform
    return if AppSetting.polling_paused?
    now = Time.current
    # System-schedule definitions (coworker journaling, ...) are registered
    # by plugin installs. Sync before evaluating any `due?` so this process
    # knows every definition its enabled plugins provide.
    Syrus::Host::Installer.sync!

    cursor = 0
    loop do
      page = with_retry(:load_page) { load_page(cursor) }
      break if page.empty?

      cursor = page.last.id
      eligible(page).each { |task| process_task(task, now) }
      break if page.size < BATCH_SIZE
    end
  end

  private

  # One bounded, primary-key-cursor page: `id > cursor ORDER BY id LIMIT n`
  # walks the primary key, so MySQL needs no filesort and each read and its
  # in-memory result are capped at BATCH_SIZE rows regardless of table size.
  def load_page(cursor)
    ScheduledTasks::Task.alive.where(state: "scheduled")
                        .where(ScheduledTasks::Task.arel_table[:id].gt(cursor))
                        .order(:id).limit(BATCH_SIZE).to_a
  end

  def eligible(tasks)
    with_retry(:check_eligibility) do
      repo_ids = Repository.active.where(id: tasks.map(&:repository_id).uniq).pluck(:id)
      user_ids = User.where(id: tasks.map(&:user_id).uniq, scheduling_paused: false).pluck(:id)
      tasks.select { |t| repo_ids.include?(t.repository_id) && user_ids.include?(t.user_id) }
    end
  end

  def process_task(task, now)
    return unless task.due?(now: now)

    ScheduledTasks::FireDueTaskJob.perform_later(task, now)
  rescue ScheduledTasks::SystemSchedules::UnknownSystemSchedule => e
    report_unknown_system_schedule(task, e, now)
  end

  # A system schedule whose definition is not registered cannot be judged
  # due or not due. It must not read as "not due": log it every poll, and
  # record a failed occurrence plus a consecutive failure (once per hour) so
  # the operator sees the schedule is broken. One task's failure never stops
  # the rest of the scan.
  def report_unknown_system_schedule(task, error, now)
    Rails.logger.error(
      "[PollScheduledTasksJob] task ##{task.id} system_key=#{task.system_key.inspect} " \
      "cannot be evaluated: #{error.class}: #{error.message}"
    )
    return unless task.record_unknown_system_schedule!(at: now)

    BackendExceptionLogging.ingest_job(
      { job: self, exception_object: error, exception: [ error.class.name, error.message ] },
      0
    )
  rescue StandardError => recording_error
    Rails.logger.error(
      "[PollScheduledTasksJob] task ##{task.id} unknown system schedule failure record failed: " \
      "#{recording_error.class}: #{recording_error.message}"
    )
  end

  # Retries a read-only poll phase on transient MySQL capacity/lock errors.
  # On exhaustion (or a non-transient error) the failure is logged with its
  # phase and attempt count and re-raised so the poll never reports success.
  def with_retry(phase)
    attempt = 0
    begin
      attempt += 1
      yield
    rescue ActiveRecord::StatementInvalid, ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked => e
      transient = transient_error?(e)
      if transient && attempt < MAX_ATTEMPTS
        Rails.logger.warn(
          "[PollScheduledTasksJob] phase=#{phase} attempt=#{attempt}/#{MAX_ATTEMPTS} " \
          "transient #{e.class}: #{e.message.to_s.truncate(200)}; retrying"
        )
        sleep(RETRY_BASE_DELAY * attempt)
        retry
      end

      outcome = transient ? "retries_exhausted" : "non_transient"
      Rails.logger.error(
        "[PollScheduledTasksJob] phase=#{phase} attempts=#{attempt} outcome=#{outcome} " \
        "#{e.class}: #{e.message.to_s.truncate(200)}"
      )
      raise ScanFailed, "poll phase #{phase} failed (#{outcome}) after #{attempt} attempt(s): #{e.class}: #{e.message.to_s.truncate(200)}"
    end
  end

  def transient_error?(error)
    causes(error).any? do |cause|
      cause.is_a?(ActiveRecord::LockWaitTimeout) ||
        cause.is_a?(ActiveRecord::Deadlocked) ||
        (defined?(Mysql2::Error) && cause.is_a?(Mysql2::Error) && cause.error_number == SORT_MEMORY_ERROR_NUMBER)
    end
  end

  def causes(error)
    chain = []
    while error && !chain.include?(error)
      chain << error
      error = error.cause
    end
    chain
  end
end
