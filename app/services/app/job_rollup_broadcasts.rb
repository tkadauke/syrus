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
        jobs = Job.where(id: pending.keys).includes(:user).index_by(&:id)
        blocked_data = work_unit_blocked_data(pending.filter_map { |job_id, entry| job_id if jobs[job_id] && entry[:changed].any? })
        pending.each do |job_id, entry|
          job = jobs[job_id] or next
          deliver_job_updated(job, entry[:changed], work_unit_blocked_data: blocked_data&.fetch(job_id, {})) if entry[:changed].any?
        rescue ActiveRecord::ActiveRecordError => e
          Rails.logger.warn("[JobRollupBroadcasts] dropped rollup for Job ##{job_id}: #{e.class}: #{e.message.to_s.truncate(200)}")
        end
        deliver_chat_statuses(pending.filter_map { |job_id, entry| jobs[job_id] if entry[:chat_status] })
      end
    end

    # A chat's job status list covers all of its Jobs, so it is read once per
    # chat and reader, not once per Job that changed: filing an Epic's Jobs
    # from one chat used to read that chat's whole list once for every Job.
    def deliver_chat_statuses(jobs)
      return if jobs.empty?

      job_ids_by_chat_id = Hash.new { |ids, chat_id| ids[chat_id] = [] }
      Job.chat_session_ids_for_status_updates(jobs).each do |job_id, chat_session_ids|
        chat_session_ids.each { |chat_session_id| job_ids_by_chat_id[chat_session_id] << job_id }
      end
      ChatSession.where(id: job_ids_by_chat_id.keys).find_each do |chat_session|
        chat_session.broadcast_app_job_status_updates(job_ids_by_chat_id.fetch(chat_session.id))
      rescue ActiveRecord::ActiveRecordError => e
        Rails.logger.warn("[JobRollupBroadcasts] dropped chat status for chat ##{chat_session.id}: #{e.class}: #{e.message.to_s.truncate(200)}")
      end
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("[JobRollupBroadcasts] dropped chat statuses for #{jobs.size} Jobs: #{e.class}: #{e.message.to_s.truncate(200)}")
    end

    # Every rolled-up Job's work-unit block in one read. When it fails, each
    # Job reads its own, so one bad row costs only that Job's rollup.
    def work_unit_blocked_data(job_ids)
      return {} if job_ids.empty?

      WorkUnits::Ownership.blocked_data_by_job_id(job_ids)
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("[JobRollupBroadcasts] reading work-unit blocks one Job at a time: #{e.class}: #{e.message.to_s.truncate(200)}")
      nil
    end

    def deliver_job_updated(job, changed, work_unit_blocked_data: nil)
      return unless job.user

      AppEvents.broadcast(
        user: job.user,
        type: "job.updated",
        resource: "job",
        id: job.id,
        changed: changed,
        revision: job.entity_revision,
        payload: { fields: App::JobEventFields.for(job, work_unit_blocked_data: work_unit_blocked_data) }
      )
    end
  end
end
