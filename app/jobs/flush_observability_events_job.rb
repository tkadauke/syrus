class FlushObservabilityEventsJob < ApplicationJob
  queue_as :low_priority_maintenance

  DELETE_BATCH_SIZE = Integer(ENV["SYRUS_OBSERVABILITY_PRUNE_BATCH_SIZE"], exception: false) || 100
  MAX_DELETE_BATCHES = Integer(ENV["SYRUS_OBSERVABILITY_PRUNE_MAX_BATCHES"], exception: false) || 50

  def perform
    PerformanceLogging.suppress do
      Observability::EventSink.flush!
      prune_expired(PerformanceLogEvent)
      prune_expired(BrowserErrorEvent, index: BrowserErrorIndex)
      prune_expired(BackendExceptionEvent)
      prune_expired(WorkflowActivityEvent)
      prune_expired(McpStartupPhaseEvent)
    end
  end

  private

  # Pruning is housekeeping that the next scheduled run repeats. Losing a MySQL
  # lock race on one table must not abort the job and starve the tables after it.
  def prune_expired(model, index: nil)
    prune_expired!(model, index: index)
  rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked => e
    Rails.logger.warn("[FlushObservabilityEventsJob] skipped pruning #{model.name} after lock contention: #{e.class}")
    0
  end

  def prune_expired!(model, index: nil)
    prune_expired_index(index, model::RETENTION.ago) if index

    # The retention sweep can be pruning performance events concurrently.
    # Claim each batch in the delete transaction so MySQL skips locked rows.
    deleted = RetentionPruner.call(
      scope: model.expired,
      batch_size: DELETE_BATCH_SIZE,
      max_batches: MAX_DELETE_BATCHES
    )
    Rails.logger.info("[FlushObservabilityEventsJob] pruned #{deleted} #{model.name} rows") if deleted.positive?
    deleted
  end

  def prune_expired_index(index, cutoff)
    MAX_DELETE_BATCHES.times do
      deleted = index.prune_before(cutoff, limit: DELETE_BATCH_SIZE)
      break if deleted.to_i < DELETE_BATCH_SIZE
    end
  end
end
