module Admission
  # The order agent Runs take a subscription's agent slots in. Each
  # subscription (ProviderAccount) has its own cap, because the cap paces the
  # tokens that subscription spends; Runs on different subscriptions never
  # wait for each other.
  #
  # A Run the cap turns away re-enqueues itself and asks again later. Without
  # an order, whichever Run asked right after a slot freed took it: a deferred
  # Run's retry is a newer queue job, so it ranked behind work that arrived
  # after it, and storage-pinned work on a busy worker's queue kept losing to
  # new work on the shared queue. One review that a whole stack of approved
  # Jobs waited on lost that race for an hour.
  #
  # So a turned-away Run records when it first started waiting and when it last
  # asked, and a Run may take a slot only when fewer live waiters are ahead of
  # it than there are free slots. Waiters from older workflows go first, then
  # by how long they have waited: ordered by wait alone, a workflow's every
  # next step went to the back of the line behind steps of every newer
  # workflow, so dozens of in-flight Jobs advanced one step at a time together
  # and none of them finished. Finishing started work first gives the same
  # throughput with far shorter Job lead times. A waiter that stopped asking
  # (cancelled, handed elsewhere, held by another gate) drops out of the line
  # after LIVE_WINDOW but keeps its place for when it asks again.
  #
  # Best-effort like the cap itself: two workers deciding at the same instant
  # can both admit, briefly overshooting by one.
  class AgentSlotQueue
    Decision = Data.define(:admit, :active, :ahead, :limit) do
      def admit? = admit
    end

    LIVE_WINDOW = 2.minutes

    def self.decide(run, limit: limit_for(run), now: Time.current)
      new(run, limit: limit, now: now).decide
    end

    # The cap of the subscription the Run spends; a Run with no subscription
    # takes the instance default. 0 means no cap.
    def self.limit_for(run)
      run.provider_account&.effective_max_concurrent_runs || ProviderAccount.default_max_concurrent_runs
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
      active = ::Run.running_agent_runs.where(provider_account_id: @run.provider_account_id).where.not(id: @run.id).count
      free = @limit - active
      return Decision.new(admit: false, active: active, ahead: nil, limit: @limit) if free <= 0

      ahead = waiters_ahead.count
      Decision.new(admit: ahead < free, active: active, ahead: ahead, limit: @limit)
    end

    private

    def waiters_ahead
      scope = ::Run.where(state: "queued", provider_account_id: @run.provider_account_id)
        .where("runs.agent_slot_deferred_at > ?", @now - LIVE_WINDOW)
        .where.not(agent_slot_waiting_since: nil)
        .where.not(id: @run.id)
        .joins(step: :workflow)
      started = @run.workflow&.created_at
      since = @run.agent_slot_waiting_since || @now
      return scope unless started

      scope.where(
        "workflows.created_at < :started OR (workflows.created_at = :started AND " \
          "(runs.agent_slot_waiting_since < :since OR (runs.agent_slot_waiting_since = :since AND runs.id < :id)))",
        started: started, since: since, id: @run.id
      )
    end
  end
end
