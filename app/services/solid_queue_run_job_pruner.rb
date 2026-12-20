class SolidQueueRunJobPruner
  def self.delete_pending_for_run!(run_id, include_claimed: false)
    new(run_id: run_id, include_claimed: include_claimed).delete_pending!
  end

  def self.delete_job_ids!(job_ids)
    ids = Array(job_ids).map(&:to_i).select(&:positive?)
    return 0 if ids.empty?

    delete_solid_queue_rows!(ids)
  end

  # Removes an unclaimed job only while its ready row remains claimable. Locking
  # the ready row serializes this transaction with Solid Queue's claim path; if
  # another worker won the claim first, there is no ready row to lock and the
  # caller must leave the job alone.
  def self.delete_ready_job_if!(job_id)
    deleted = false
    SolidQueue::Job.transaction do
      job = SolidQueue::Job.lock.find_by(id: job_id, finished_at: nil)
      ready = SolidQueue::ReadyExecution.lock.find_by(job_id: job_id) if job
      next unless job && ready
      next unless yield(job)

      next unless SolidQueue::ReadyExecution.where(id: ready.id).delete_all == 1
      raise ActiveRecord::Rollback if SolidQueue::ClaimedExecution.where(job_id: job_id).exists?

      deleted = SolidQueue::Job.where(id: job_id, finished_at: nil).delete_all == 1
      raise ActiveRecord::Rollback unless deleted
    end
    deleted
  end

  # Scheduled jobs have not reached the ready queue yet, but they are still
  # pending work that must be removed when a Run is deliberately re-enqueued.
  # Lock the scheduled row and recheck for a claim before deleting the Job so
  # the same claim-safety guarantee applies to both pending execution states.
  def self.delete_scheduled_job_if!(job_id)
    deleted = false
    SolidQueue::Job.transaction do
      job = SolidQueue::Job.lock.find_by(id: job_id, finished_at: nil)
      scheduled = SolidQueue::ScheduledExecution.lock.find_by(job_id:) if job
      next unless job && scheduled
      next unless yield(job)
      next if SolidQueue::ClaimedExecution.where(job_id:).exists?

      next unless SolidQueue::ScheduledExecution.where(id: scheduled.id).delete_all == 1
      raise ActiveRecord::Rollback if SolidQueue::ClaimedExecution.where(job_id:).exists?

      deleted = SolidQueue::Job.where(id: job_id, finished_at: nil).delete_all == 1
      raise ActiveRecord::Rollback unless deleted
    end
    deleted
  end

  def initialize(run_id:, include_claimed: false)
    @run_id = run_id.to_i
    @include_claimed = include_claimed
  end

  def delete_pending!
    return 0 unless run_id.positive?

    ids = matching_job_ids
    return 0 if ids.empty?

    return self.class.delete_job_ids!(ids) if include_claimed

    ids.count do |job_id|
      self.class.delete_ready_job_if!(job_id) { true } ||
        self.class.delete_scheduled_job_if!(job_id) { true }
    end
  rescue NameError, ActiveRecord::StatementInvalid, ActiveRecord::NoDatabaseError => e
    Rails.logger.warn("[SolidQueueRunJobPruner] failed to prune pending RunJob rows for Run ##{run_id}: #{e.class}: #{e.message}")
    0
  end

  private

  attr_reader :run_id, :include_claimed

  def matching_job_ids
    scope = SolidQueue::Job
      .where(class_name: "RunJob", finished_at: nil)

    scope = scope.where.not(id: SolidQueue::ClaimedExecution.select(:job_id)) unless include_claimed

    if mysql?
      scope.where("JSON_UNQUOTE(JSON_EXTRACT(arguments, '$.arguments')) = ?", JSON.generate([ run_id ])).pluck(:id)
    else
      scope.limit(2_000).filter_map do |job|
        job.id if active_job_arguments(job.arguments) == [ run_id ]
      end
    end
  end

  def mysql?
    SolidQueue::Job.connection.adapter_name.downcase.include?("mysql")
  end

  def active_job_arguments(arguments)
    payload = arguments.is_a?(String) ? JSON.parse(arguments) : arguments
    args = payload.is_a?(Hash) ? (payload["arguments"] || payload[:arguments]) : payload
    args.is_a?(Array) ? args : nil
  rescue JSON::ParserError, TypeError
    nil
  end

  def self.delete_solid_queue_rows!(ids)
    SolidQueue::ReadyExecution.where(job_id: ids).delete_all if defined?(SolidQueue::ReadyExecution)
    SolidQueue::ScheduledExecution.where(job_id: ids).delete_all if defined?(SolidQueue::ScheduledExecution)
    SolidQueue::ClaimedExecution.where(job_id: ids).delete_all if defined?(SolidQueue::ClaimedExecution)
    SolidQueue::BlockedExecution.where(job_id: ids).delete_all if defined?(SolidQueue::BlockedExecution)
    SolidQueue::FailedExecution.where(job_id: ids).delete_all if defined?(SolidQueue::FailedExecution)
    SolidQueue::Job.where(id: ids).delete_all
  end
end
