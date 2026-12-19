class Coworkers::BranchLifecycle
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
    guard = Coworkers::PushGuard.new(coworker: @coworker)
    source = home(@coworker.handle)
    Coworkers::OperationLock.with(@coworker) do
      @coworker.reload
      ensure_idle!
      destination = available_archive_branch
      @remote.copy!(source:, destination:, guard: guard)
      begin
        Syrus::Host::Record.transaction do
          archive_chats!
          @coworker.destroy!
          @remote.guarded_delete!(source, guard: guard)
        end
      rescue StandardError => error
        restore_original_ref!(source:, replacement: destination, guard: guard)
        remove_compensating_ref(destination, guard)
        raise error
      end
      destination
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

  def ensure_idle!
    chats = Syrus::Host::ChatSessions.where(id: Coworkers::Chat.where(coworker_id: @coworker.id).select(:chat_session_id))
    blockers = chats.where(turn_in_flight: true).map { |chat| blocker("chat_turn", chat.id, "/chats/#{chat.id}") }
    blockers.concat(chats.joins(:queued_messages).distinct.map { |chat| blocker("queued_message", chat.id, "/chats/#{chat.id}") })
    blockers.concat(active_background_runs)
    blockers.concat(pending_deliveries)
    raise Coworkers::OperationLock::Busy.new("coworker has active work", blockers:) if blockers.any?
  end

  def active_background_runs
    active_runs = Syrus::Host::Runs.joins(:job, :step)
      .where(state: %w[queued running], jobs: { origin: "coworkers", origin_id: @coworker.id.to_s }, steps: { kind: "coworker_run" })
    run_step_ids = active_runs.pluck(:step_id)
    runs = active_runs.map { |run| blocker("background_run", run.id, "/runs/#{run.id}") }
    steps = Syrus::Host::Steps.joins(workflow: :job)
      .where(state: %w[queued running], kind: "coworker_run", jobs: { origin: "coworkers", origin_id: @coworker.id.to_s })
      .where.not(id: run_step_ids)
      .map { |step| blocker("background_run", step.id, "/workflows/#{step.workflow_id}") }
    runs + steps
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
      link.update!(
        archived_coworker_name: @coworker.name,
        archived_coworker_handle: @coworker.handle,
        archived_coworker_accent_hex: @coworker.accent_hex,
        archived_coworker_avatar_key: @coworker.avatar_key
      )
    end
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
