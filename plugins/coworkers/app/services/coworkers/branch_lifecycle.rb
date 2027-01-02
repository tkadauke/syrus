class Coworkers::BranchLifecycle
  def self.repair_main_chats!
    deleted = Syrus::Host::ChatSessions.where.not(deleted_at: nil)
    candidates = Coworkers::Chat.where(role: "main", chat_session_id: deleted.select(:id))
    Coworkers::Coworker.where(id: candidates.select(:coworker_id)).in_batches(of: 50) do |batch|
      Coworkers::Coworker.transaction do
        parents = batch.where(state: %w[active paused]).order(:id).lock.index_by(&:id)
        candidates.where(coworker_id: parents.keys).preload(:chat_session).each do |link|
          next unless Syrus::Host::ChatSessions.restore_from_archive!(link.chat_session)

          owner_id = parents.fetch(link.coworker_id).owner_user_id
          link.chat_session.chat_participants.where(user_id: owner_id).update_all(hidden_at: nil)
        end
      end
    end
  end

  def initialize(coworker, remote: nil, date: Date.current)
    @coworker = coworker
    @remote = remote || remote_for(coworker)
    @date = date
  end

  def rename!(handle:)
    normalized = Syrus::Host::Handles.normalize(handle)
    return @coworker if normalized == @coworker.handle

    candidate = @coworker.dup
    candidate.handle = normalized
    raise ActiveRecord::RecordInvalid, candidate unless candidate.valid?

    old_handle = @coworker.handle
    old_branch = home(old_handle)
    new_branch = home(normalized)
    guard = Coworkers::PushGuard.new(coworker: @coworker)
    destination_guard = Coworkers::PushGuard.new(coworker: @coworker.dup.tap { |copy| copy.handle = normalized })

    Coworkers::OperationLock.with(@coworker) do
      @coworker.reload
      ensure_idle!
      @remote.copy!(source: old_branch, destination: new_branch, guard: RenameGuard.new(guard, destination_guard))
      begin
        Syrus::Host::Record.transaction do
          @coworker.update_columns(handle: normalized)
          Syrus::Host::Handles.rename!(owner: @coworker, handle: normalized)
          @remote.guarded_delete!(old_branch, guard: guard)
        end
      rescue StandardError => error
        restore_original_ref!(source: old_branch, replacement: new_branch, guard: RenameGuard.new(guard, destination_guard))
        remove_compensating_ref(new_branch, destination_guard)
        @coworker.reload
        raise error
      end
    end
    @coworker.reload
  end

  def archive!
    Coworkers::OperationLock.with(@coworker) do
      Syrus::Host::Record.transaction do
        @coworker.lock!
        next @coworker if @coworker.state == "archived"

        ensure_idle!
        # State is the admission gate. Persist it before quiescing queued work
        # so dispatchers that acquire their own locks can no longer start it.
        @coworker.update!(state: "archived")
        archive_chats!
        pause_schedules!
        cancel_queued_background_work!
      end
      @coworker
    end
  end

  def restore!
    Coworkers::OperationLock.with(@coworker) do
      Syrus::Host::Record.transaction do
        @coworker.lock!
        next @coworker if @coworker.state == "paused"
        raise ArgumentError, "only an archived coworker can be restored" unless @coworker.state == "archived"

        @coworker.update!(state: "paused")
        restore_chats!
      end
      @coworker
    end
  end

  private

  RenameGuard = Struct.new(:source_guard, :destination_guard) do
    def allow!(ref)
      source_guard.allow!(ref)
    rescue Coworkers::PushGuard::ForeignRef
      destination_guard.allow!(ref)
    end
  end

  def self.blockers_by_id(ids)
    blockers = Hash.new { |hash, id| hash[id] = [] }
    turning = Syrus::Host::ChatSessions.where(turn_in_flight: true)
    Coworkers::Chat.where(coworker_id: ids, chat_session_id: turning.select(:id)).pluck(:coworker_id, :chat_session_id).each do |owner, id|
      blockers[owner] << { kind: "chat_turn", id:, path: "/chats/#{id}" }
    end
    jobs = { origin: "coworkers", origin_id: ids.map(&:to_s) }
    runs = Syrus::Host::Runs.joins(:job, :step).where(state: "running", jobs:, steps: { kind: "coworker_run" })
    run_steps = runs.pluck("jobs.origin_id", :id, :step_id).map do |owner, id, step_id|
      blockers[owner.to_i] << { kind: "background_run", id:, path: "/runs/#{id}" }
      step_id
    end
    Syrus::Host::Steps.joins(workflow: :job).where(state: "running", kind: "coworker_run", jobs:)
      .where.not(id: run_steps).pluck("jobs.origin_id", :id, :workflow_id).each do |owner, id, workflow_id|
        blockers[owner.to_i] << { kind: "background_run", id:, path: "/workflows/#{workflow_id}" }
      end
    blockers
  end

  def ensure_idle!
    blockers = self.class.blockers_by_id([ @coworker.id ])[@coworker.id]
    raise Coworkers::OperationLock::Busy.new("coworker has active work", blockers:) if blockers.any?
  end

  def blocker(kind, id, path) = { kind:, id:, path: }

  def pending_deliveries
    # Test runs use Active Job's in-memory adapter because Solid Queue tables are not loaded in the test database.
    test_jobs = ActiveJob::Base.queue_adapter.respond_to?(:enqueued_jobs) ? ActiveJob::Base.queue_adapter.enqueued_jobs : []
    blockers = test_jobs.filter_map.with_index do |job, index|
      next unless job[:job].to_s.in?([ "Coworkers::MessageDeliveryJob", "Coworkers::MentionDeliveryJob" ])
      next unless Array(job[:args]).first(2).include?(@coworker.id)

      blocker("pending_delivery", job[:job_id] || index, nil)
    end
    return blockers unless defined?(SolidQueue::Job) && SolidQueue::Job.connection.table_exists?(:solid_queue_jobs)

    SolidQueue::Job.where(class_name: %w[Coworkers::MessageDeliveryJob Coworkers::MentionDeliveryJob], finished_at: nil).find_each do |job|
      arguments = JSON.parse(job.arguments).fetch("arguments", []).first(2)
      blockers << blocker("pending_delivery", job.id, nil) if arguments.include?(@coworker.id)
    rescue JSON::ParserError
      next
    end
    blockers.uniq { |entry| [ entry[:kind], entry[:id] ] }
  end

  def archive_chats!
    now = Time.current
    @coworker.coworker_chats.includes(:chat_session).find_each do |link|
      link.chat_session.chat_participants.where(user_id: @coworker.owner_user_id).update_all(hidden_at: now)
    end
  end

  def restore_chats!
    @coworker.coworker_chats.includes(:chat_session).find_each do |link|
      Syrus::Host::ChatSessions.restore_from_archive!(link.chat_session) if link.main?
      link.chat_session.chat_participants.where(user_id: @coworker.owner_user_id).update_all(hidden_at: nil)
    end
  end

  def pause_schedules!
    @coworker.schedules.where(state: "scheduled").find_each { |task| task.pause!(reason: "auto") }
  end

  def cancel_queued_background_work!
    scope = { jobs: { origin: "coworkers", origin_id: @coworker.id.to_s }, steps: { kind: "coworker_run" } }
    Syrus::Host::Runs.joins(:job, :step).where(state: "queued", **scope).find_each(&:cancel!)
    Syrus::Host::Steps.joins(workflow: :job)
      .where(state: "queued", kind: "coworker_run", jobs: scope[:jobs])
      .find_each(&:cancel!)
  end

  def available_archive_branch
    base = "coworkers/archived/#{@coworker.handle}-#{@date.iso8601}"
    candidate = base
    suffix = 1
    while @remote.branch_exists?(candidate)
      suffix += 1
      candidate = "#{base}-#{suffix}"
    end
    candidate
  end

  def home(handle) = "coworkers/#{handle}"

  def restore_original_ref!(source:, replacement:, guard:)
    return if @remote.branch_exists?(source)

    @remote.copy!(source: replacement, destination: source, guard:)
  end

  def remove_compensating_ref(branch, guard)
    @remote.guarded_delete!(branch, guard:) if @remote.branch_exists?(branch)
  rescue StandardError => cleanup_error
    Rails.logger.error("[Coworkers::BranchLifecycle] failed to remove compensating ref #{branch}: #{cleanup_error.message}")
  end

  def remote_for(coworker)
    match = coworker.workspace_repo.match(%r{github\.com[:/]([^/]+)/([^/]+?)(?:\.git)?\z}i)
    raise ArgumentError, "invalid workspace repository" unless match

    Coworkers::RemoteWorkspace.new(owner: match[1], name: match[2], user: coworker.owner_user)
  end
end
