module App
  # The Job-level rollup a Job, Workflow, Step or Run save broadcasts: one
  # "job.updated" event carrying App::JobEventFields, and the status of the
  # Job in every chat that tracks it (ChatJobStatusQuery). Each costs dozens
  # of queries, and one request saves those records dozens of times: filing
  # and starting a five-Job Epic from chat recomputed both on every save and
  # ran 8,000 statements (54 s) in production.
  #
  # Inside `coalescing`, the rollup is recorded instead of sent, and sent once
  # per Job when the block ends -- from the Job's final state, with the union
  # of every change it saw. Outside it (background work), it is sent at once,
  # as before. Resource-specific Workflow/Step/Run patch events are cheap and
  # are not coalesced. Like every app event, a rollup is a UI hint: a failure
  # to send one is logged and dropped, never raised into the work.
  module JobRollupBroadcasts
    module_function

    def coalescing
      return yield if Current.job_rollup_broadcasts

      Current.job_rollup_broadcasts = {}
      begin
        yield
      ensure
        pending = Current.job_rollup_broadcasts
        Current.job_rollup_broadcasts = nil
        flush(pending)
      end
    end

    def job_updated(job, changed:)
      return if job.nil? || AppEvents.silenced?

      if (pending = Current.job_rollup_broadcasts)
        entry = pending[job.id] ||= { changed: [], chat_status: false }
        entry[:changed] |= Array(changed).map(&:to_s)
      else
        deliver_job_updated(job, changed)
      end
    end

    def chat_status(job)
      return if job.nil? || AppEvents.silenced?

      if (pending = Current.job_rollup_broadcasts)
        (pending[job.id] ||= { changed: [], chat_status: false })[:chat_status] = true
      else
        job.deliver_app_chat_job_status_updates
      end
    end

    def flush(pending)
      return if pending.blank?

      ActiveRecord.after_all_transactions_commit do
        jobs = Job.where(id: pending.keys).index_by(&:id)
        pending.each do |job_id, entry|
          job = jobs[job_id] or next
          deliver_job_updated(job, entry[:changed]) if entry[:changed].any?
          job.deliver_app_chat_job_status_updates if entry[:chat_status]
        rescue ActiveRecord::ActiveRecordError => e
          Rails.logger.warn("[JobRollupBroadcasts] dropped rollup for Job ##{job_id}: #{e.class}: #{e.message.to_s.truncate(200)}")
        end
      end
    end

    def deliver_job_updated(job, changed)
      return unless job.user

      AppEvents.broadcast(
        user: job.user,
        type: "job.updated",
        resource: "job",
        id: job.id,
        changed: changed,
        revision: job.entity_revision,
        payload: { fields: App::JobEventFields.for(job) }
      )
    end
  end
end
