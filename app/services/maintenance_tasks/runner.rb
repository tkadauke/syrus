module MaintenanceTasks
  class Runner
    TARGET_BATCH_SECONDS = 15.0
    CHECKPOINT_CLAIM_KEY = "_syrus_batch_claim".freeze
    CLAIM_RETRY_DELAY = 30.seconds

    def initialize(task, chain_token: task.chain_token, claim_owner: SecureRandom.uuid)
      @task = task
      @chain_token = chain_token
      @claim_owner = claim_owner
      @definition = task.definition
    end

    def call
      claim_result = claim_checkpoint
      if claim_result == :deferred
        MaintenanceTaskRunJob.set(wait: CLAIM_RETRY_DELAY).perform_later(@task.id, @chain_token)
        return
      end

      claim = claim_result
      return unless claim

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = @definition.perform_batch(@task)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      current_step_key = @task.current_step_key
      current_step_title = @task.current_step_title
      checkpoint = @task.checkpoint

      task = MaintenanceTask.find(@task.id)
      replacement_chain_token = nil
      task.with_lock do
        task.reload(lock: true)
        return unless owns_claim?(task, claim)
        chain_changed = task.chain_token != @chain_token

        completed = task.completed_units.to_i + result.processed.to_i
        failed =
          if result.clear_failed_units
            result.failed.to_i
          else
            task.failed_units.to_i + result.failed.to_i
          end
        total = adjusted_total_units(task, completed)
        task.checkpoint_will_change!
        task.assign_attributes(
          completed_units: completed,
          failed_units: failed,
          total_units: total,
          current_step_key: current_step_key,
          current_step_title: current_step_title,
          checkpoint: checkpoint.deep_dup.except(CHECKPOINT_CLAIM_KEY),
          eta_seconds: eta_seconds(completed, total, elapsed, result.processed.to_i),
          last_error: nil
        )

        if result.done && task.state == "running"
          task.finished_at = Time.current
          task.eta_seconds = 0

          if failed.positive? && !result.non_blocking_failures
            task.state = "failed"
            task.last_error = result.message.presence || "Maintenance task completed with #{failed} failed item(s)."
          else
            task.state = "succeeded"
            task.completed_units = task.total_units if task.total_units.positive?
          end
        end

        task.save!
        task.log!(
          result.message.presence || "Processed #{result.processed.to_i} item(s).",
          level: result.level.presence || "progress",
          metadata: result.metadata.merge(elapsed_seconds: elapsed.round(3))
        )
        replacement_chain_token = task.chain_token if chain_changed && task.state == "running"
      end

      if replacement_chain_token
        MaintenanceTaskRunJob.perform_later(@task.id, replacement_chain_token)
        return
      end

      @task.reload
      if current_chain?(@task)
        MaintenanceTaskRunJob.set(wait: next_batch_delay).perform_later(@task.id, @chain_token)
      end
    rescue StandardError => e
      replacement_chain_token = fail_current_chain!(e, claim) if claim && @task.persisted?
      MaintenanceTaskRunJob.perform_later(@task.id, replacement_chain_token) if replacement_chain_token
      raise
    end

    private

    def claim_checkpoint
      claim = nil
      @task.with_lock do
        @task.reload(lock: true)
        return unless current_chain?(@task)
        existing_claim = @task.checkpoint.to_h[CHECKPOINT_CLAIM_KEY].to_h
        if existing_claim.present?
          claim = existing_claim if existing_claim["owner"] == @claim_owner && existing_claim["chain_token"] == @chain_token
          next if claim || existing_claim["chain_token"] == @chain_token
          if claim_owner_live?(existing_claim["owner"])
            claim = :deferred
            next
          end
        end

        claim = {
          "id" => SecureRandom.uuid,
          "owner" => @claim_owner,
          "after_id" => checkpoint_after_id(@task),
          "chain_token" => @chain_token
        }
        @task.checkpoint_will_change!
        @task.checkpoint[CHECKPOINT_CLAIM_KEY] = claim
        @task.save!
      end
      claim
    end

    def checkpoint_after_id(task)
      task.checkpoint.to_h["after_id"].to_i
    end

    def current_chain?(task)
      task.state == "running" && task.chain_token == @chain_token
    end

    def owns_claim?(task, claim)
      stored = task.checkpoint.to_h[CHECKPOINT_CLAIM_KEY].to_h
      stored["id"] == claim["id"] &&
        stored["chain_token"] == @chain_token &&
        checkpoint_after_id(task) == claim["after_id"]
    end

    def claim_owner_live?(owner)
      SolidQueue::ClaimedExecution
        .joins(:job, :process)
        .where(solid_queue_jobs: { active_job_id: owner, finished_at: nil })
        .exists?
    rescue ActiveRecord::ActiveRecordError
      # Queue state is a safety check. If it cannot be read, keep the existing
      # claim rather than risk overlapping a batch that may still be running.
      true
    end

    def fail_current_chain!(error, claim)
      replacement_chain_token = nil
      @task.with_lock do
        @task.reload(lock: true)
        return if claim && !owns_claim?(@task, claim)

        @task.checkpoint_will_change!
        @task.checkpoint.delete(CHECKPOINT_CLAIM_KEY)
        unless current_chain?(@task)
          @task.save!
          replacement_chain_token = @task.chain_token if @task.state == "running"
          next
        end

        @task.update!(state: "failed", last_error: "#{error.class}: #{error.message}")
        @task.log!("#{error.class}: #{error.message}", level: "error")
      end
      replacement_chain_token
    end

    # Busy MySQL: this many statements executing at once means foreground
    # work is already competing, so background batches step aside.
    BUSY_THREADS_RUNNING = 12
    BUSY_BACKOFF = 60.seconds

    # Batches used to run back-to-back with no pause at all. A one-off
    # backfill over ~50 million rows did that for hours, held MySQL at its
    # memory limit, and took production down when the database stopped
    # answering its health probe. Each batch now waits its definition's
    # pause, and a full minute while the database is visibly busy.
    def next_batch_delay
      pause = @definition.class.definition_pause_between_batches.to_f
      database_busy? ? [ pause, BUSY_BACKOFF.to_f ].max : pause
    end

    def database_busy?
      connection = ActiveRecord::Base.connection
      return false unless connection.adapter_name.match?(/mysql/i)

      row = connection.select_rows("SHOW GLOBAL STATUS LIKE 'Threads_running'").first
      row.present? && row.last.to_i >= BUSY_THREADS_RUNNING
    rescue StandardError
      false
    end

    def eta_seconds(completed, total, elapsed, processed)
      return nil if total.to_i <= 0 || completed.to_i <= 0 || processed.to_i <= 0

      rate = processed / elapsed.clamp(0.001, TARGET_BATCH_SECONDS)
      ((total - completed).clamp(0, total) / rate).round
    end

    def adjusted_total_units(task, completed)
      total = task.total_units.to_i
      return total if completed <= total

      completed + @definition.estimate_total_units
    end
  end
end
