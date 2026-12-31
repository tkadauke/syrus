class AppEvents
  # Deliveries counted by `resource` -- a closed, bounded set of model-ish
  # names ("job", "workflow", "step", "run", "chat", "epic", "repository",
  # "notification", ...), the same set app/frontend/lib/appEvents.ts's
  # `queryKeysFor` switches on -- so it stays a legitimate cardinality-
  # allowlist entry rather than an identifier. This is the "event" half of
  # the frontend event-to-request amplification signal: paired with
  # App::JobWorkflowsSnapshotCache's `detail_snapshot_requests_total`, an
  # operator can compare how many events a resource generates against how
  # many requests those events actually cause.
  def self.declare_metrics!
    Syrus::Metrics.declare do
      counter :app_events_delivered_total, tags: %i[resource], cluster: true,
              comment: "Application events broadcast to a user channel or a Job/Chat resource channel, by resource, " \
                       "from every process -- the event half of the event-to-request amplification signal " \
                       "(GLOBAL -- aggregate with max by, never sum). See Metrics::AmplificationSampler."
    end
  end
  declare_metrics!

  # App events are UI hints: nothing reads one back, and the work that sends
  # one never depends on it being sent (see sequence_or_nil). Work with no UI
  # waiting on it can silence them on its thread -- the spec harness does,
  # unless an example asks for them -- and then no entry point builds a
  # payload, takes a sequence number or broadcasts anything.
  SILENCED = :syrus_app_events_silenced

  def self.silenced? = Thread.current[SILENCED] == true

  def self.silenced=(value)
    Thread.current[SILENCED] = value ? true : nil
  end

  # Every event broadcast to a user's app channel is stamped with a
  # per-user monotonically increasing `sequence`, so the frontend can
  # detect a dropped delivery (a sequence gap) and recover with one
  # targeted refresh instead of trusting delivery order or wall-clock
  # `occurred_at`. `revision`, when the caller has one (a Revisionable
  # resource), lets the frontend's normalized entity store ignore a
  # duplicate or out-of-order event outright instead of merely detecting
  # a gap. See app/frontend/lib/appEvents.ts and entityStore.ts.
  #
  # The sequence is a counter on the user's row, and every broadcast for that
  # user increments it. Called inside a caller's transaction, that increment
  # joined it and held the user's row lock until the whole outer transaction
  # committed -- on an instance where one user owns nearly all the work, that
  # row is effectively a global lock, and a single slow transaction made every
  # other broadcast time out after 50 seconds, failing Runs (one an already
  # approved review) on unrelated workflows. Broadcast after the outermost
  # transaction commits instead: immediately when none is open, and never for
  # a change that rolls back.
  def self.broadcast(user:, type:, resource:, id: nil, changed: [], payload: nil, revision: nil, occurred_at: Time.current)
    return if silenced?

    ActiveRecord.after_all_transactions_commit do
      deliver_broadcast(user:, type:, resource:, id:, changed:, payload:, revision:, occurred_at:)
    end
  end

  def self.deliver_broadcast(user:, type:, resource:, id:, changed:, payload:, revision:, occurred_at:)
    event = {
      v: ApiVersion::CURRENT,
      type: type.to_s,
      resource: resource.to_s,
      id: id,
      sequence: sequence_or_nil(user, type),
      changed: Array(changed).map(&:to_s),
      occurred_at: occurred_at.iso8601(3)
    }
    event.delete(:sequence) if event[:sequence].nil?
    event[:revision] = revision unless revision.nil?
    event[:payload] = payload if payload

    AppUserChannel.broadcast_to(user, event.as_json)
    record_delivery(resource)
  end
  private_class_method :deliver_broadcast

  # Detailed per-resource broadcasts, delivered only to JobChannel/ChatChannel
  # subscribers actively observing that one Job or Chat (see
  # app/channels/job_channel.rb, chat_channel.rb) -- never to AppUserChannel.
  # ActionCable drops a broadcast to a stream with no live subscribers, so a
  # resource nobody has open costs nothing beyond the pub/sub publish; this is
  # the mechanism that keeps high-churn payloads (Workflow/Step/Run field
  # patches, chat message tails) off the global per-user channel every other
  # tab that user has open would otherwise receive regardless of what it's
  # looking at.
  #
  # Deliberately omits `sequence`: the frontend's per-user gap detection only
  # tracks the sequenced AppUserChannel stream (see trackAppEventSequence in
  # app/frontend/lib/appEvents.ts), and an event without a `sequence` is
  # always applied directly rather than participating in gap/duplicate
  # detection. That's safe here because these events are independently
  # idempotent and order-independent: entity-store patches merge by
  # `revision` (see entityStore.ts#upsertEntity), and chat message tails
  # merge by message id (see replaceMessageTail). Continuity after a
  # reconnect is instead handled by a bounded, resource-scoped refetch when
  # the JobChannel/ChatChannel subscription itself reconnects (see
  # subscribeToJobResourceEvents/subscribeToChatResourceEvents).
  def self.broadcast_job_resource(job_id:, type:, resource:, id:, changed: [], payload: nil, revision: nil, occurred_at: Time.current)
    return if silenced?

    ActionCable.server.broadcast(
      JobChannel.stream_name(job_id),
      resource_event(type: type, resource: resource, id: id, changed: changed, payload: payload, revision: revision, occurred_at: occurred_at).merge("job_id" => job_id)
    )
    record_delivery(resource)
  end

  def self.broadcast_chat_resource(chat_session_id:, type:, resource:, id:, changed: [], payload: nil, revision: nil, occurred_at: Time.current)
    return if silenced?

    event = resource_event(type: type, resource: resource, id: id, changed: changed, payload: payload, revision: revision, occurred_at: occurred_at)
    # Everyone ChatChannel lets subscribe: participants, and users the chat is
    # shared with (read-only viewers, who are never participants). Shared
    # viewers used to be left out, so a chat open in a shared viewer's tab
    # never received a new message.
    participant_ids = ChatParticipant.where(chat_session_id: chat_session_id).pluck(:user_id)
    viewer_ids = ChatShare.where(chat_session_id: chat_session_id, target_type: "User").pluck(:target_id)
    (participant_ids + viewer_ids).uniq.each do |user_id|
      ActionCable.server.broadcast(ChatChannel.stream_name(chat_session_id, user_id), event)
    end
    record_delivery(resource)
  end

  def self.record_delivery(resource)
    app_events_delivered_counter.increment(tags: { resource: resource.to_s })
  end
  private_class_method :record_delivery

  def self.app_events_delivered_counter
    Syrus::Metrics.counter(:syrus_app_events_delivered_total)
  rescue Syrus::Metrics::UnknownMetric
    declare_metrics!
    Syrus::Metrics.counter(:syrus_app_events_delivered_total)
  end
  private_class_method :app_events_delivered_counter

  def self.resource_event(type:, resource:, id:, changed:, payload:, revision:, occurred_at:)
    event = {
      v: ApiVersion::CURRENT,
      type: type.to_s,
      resource: resource.to_s,
      id: id,
      changed: Array(changed).map(&:to_s),
      occurred_at: occurred_at.iso8601(3)
    }
    event[:revision] = revision unless revision.nil?
    event[:payload] = payload if payload
    event.as_json
  end
  private_class_method :resource_event

  # Two statements rather than one atomic RETURNING-style query, to stay
  # portable across SQLite (dev/test) and MySQL (prod) -- but they must run
  # inside one transaction, not as independent calls. An `UPDATE` always
  # takes a lock covering the updated row for the rest of the transaction
  # (an exclusive row lock under MySQL/InnoDB; SQLite's single writer-lock
  # covers the whole database once a transaction has written). Wrapping the
  # update and the follow-up read in the same transaction means no other
  # call can modify this counter in between: the `pick` below is guaranteed
  # to see exactly the value *this* call's `update_all` produced, not a
  # value that raced ahead of it. Without the transaction, two concurrent
  # broadcasts for the same user could both read the same post-increment
  # value and be stamped with an identical `sequence` -- and since the
  # frontend drops a repeated/non-advancing `sequence` outright as a
  # duplicate (see trackAppEventSequence in app/frontend/lib/appEvents.ts),
  # that would silently discard one of the two broadcasts instead of
  # merely mis-detecting a duplicate.
  # A broadcast is a UI hint; the work that triggered it must not fail
  # because the user's sequence counter is contended. A grader Run failed on
  # exactly that: its checkout committed, the after-commit progress broadcast
  # waited out the lock timeout on the user's row, and the exception escaped
  # into the step. Deliver such an event unsequenced instead -- the frontend
  # applies an event without `sequence` directly, the same way it treats the
  # per-resource Job and Chat streams.
  def self.sequence_or_nil(user, type)
    next_sequence(user)
  rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked => e
    Rails.logger.warn("[AppEvents] delivering #{type} unsequenced for user ##{user.id}: #{e.class}")
    nil
  end
  private_class_method :sequence_or_nil

  def self.next_sequence(user)
    User.transaction do
      User.where(id: user.id).update_all("app_event_sequence = app_event_sequence + 1")
      User.where(id: user.id).pick(:app_event_sequence).to_i
    end
  end
  private_class_method :next_sequence
end
