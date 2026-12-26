module Admission
  # First-come, first-served order for the global agent-run cap
  # (AppSetting.max_concurrent_agent_runs).
  #
  # A Run the cap turns away re-enqueues itself and asks again later. Without
  # an order, whichever Run asked right after a slot freed took it: a deferred
  # Run's retry is a newer queue job, so it ranked behind work that arrived
  # after it, and storage-pinned work on a busy worker's queue kept losing to
  # new work on the shared queue. One review that a whole stack of approved
  # Jobs waited on lost that race for an hour.
  #
  # So a turned-away Run records when it first started waiting and when it last
  # asked. A Run may take a slot only when fewer live waiters are ahead of it
  # than there are free slots; new work queues behind them. A waiter that
  # stopped asking (cancelled, handed elsewhere, held by another gate) drops out
  # of the line after LIVE_WINDOW but keeps its place for when it asks again.
  #
  # Best-effort like the cap itself: two workers deciding at the same instant
  # can both admit, briefly overshooting by one.
  class AgentSlotQueue
    Decision = Data.define(:admit, :active, :ahead, :limit) do
      def admit? = admit
    end

    LIVE_WINDOW = 2.minutes

    def self.decide(run, limit:, now: Time.current)
      new(run, limit: limit, now: now).decide
    end

    def self.record_wait!(run, now: Time.current)
      run.update_columns(
        agent_slot_waiting_since: run.agent_slot_waiting_since || now,
        agent_slot_deferred_at: now
      )
    end

    def initialize(run, limit:, now:)
      @run = run
      @limit = limit
      @now = now
    end

    def decide
      active = ::Run.running_agent_runs.where.not(id: @run.id).count
      free = @limit - active
      return Decision.new(admit: false, active: active, ahead: nil, limit: @limit) if free <= 0

      ahead = waiters_ahead.count
      Decision.new(admit: ahead < free, active: active, ahead: ahead, limit: @limit)
    end

    private

    def waiters_ahead
      scope = ::Run.where(state: "queued")
        .where("runs.agent_slot_deferred_at > ?", @now - LIVE_WINDOW)
        .where.not(agent_slot_waiting_since: nil)
        .where.not(id: @run.id)
      since = @run.agent_slot_waiting_since
      return scope unless since

      scope.where(
        "runs.agent_slot_waiting_since < :since OR (runs.agent_slot_waiting_since = :since AND runs.id < :id)",
        since: since, id: @run.id
      )
    end
  end
end
