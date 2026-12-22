require "json"

class ChatGoalWakeup
  SOURCE_KIND_PREFIX = "goal_".freeze

  def self.publish_start!(goal)
    goal.reload
    new(goal: goal).publish!(
      kind: "goal_started",
      subject: "Goal started",
      summary: "Goal #{goal.id} was started.",
      dedupe_key: "goal:#{goal.id}:start:#{goal.updated_at.utc.iso8601(6)}",
      work_state: { "action" => "start" }
    )
  end

  def self.publish_control!(goal, action:)
    new(goal: goal).publish!(
      kind: "goal_#{action}",
      subject: "Goal #{action}",
      summary: "Goal #{goal.id} was #{action}.",
      dedupe_key: "goal:#{goal.id}:control:#{action}:#{goal.updated_at.to_i}",
      work_state: { "action" => action }
    )
  end

  def self.publish_work_event!(goal:, kind:, subject:, summary:, repository: nil, job: nil, epic: nil, proposal: nil, work_state: {}, dedupe_key:)
    new(goal: goal).publish!(
      kind: "#{SOURCE_KIND_PREFIX}#{kind}",
      subject: subject,
      summary: summary,
      repository: repository,
      job: job,
      epic: epic,
      proposal: proposal,
      work_state: work_state,
      dedupe_key: dedupe_key
    )
  end

  def self.publish_iteration!(goal:, user_message:, termination_category:, continue:, progress_signature:)
    new(goal: goal).publish_iteration!(
      user_message: user_message,
      termination_category: termination_category,
      continue: continue,
      progress_signature: progress_signature
    )
  end

  def initialize(goal:)
    @goal = goal
    @chat_session = goal.chat_session
  end

  def publish!(kind:, subject:, summary:, repository: nil, job: nil, epic: nil, proposal: nil, work_state: {}, dedupe_key:)
    return unless @goal&.active?

    event = nil
    created = false
    ChatScopedEvent.transaction(requires_new: true) do
      event = ChatScopedEvent.record!(
        chat_session: @chat_session,
        source_kind: kind,
        payload: payload_for(kind, subject, summary, work_state),
        repository: repository || job&.repository || epic&.repository || @goal.repository,
        job: job,
        epic: epic,
        proposal: proposal,
        dedupe_key: dedupe_key
      )
      created = event.previously_new_record?
    end
    return event unless created

    enqueue_continuation!(event)
    event
  end

  def publish_iteration!(user_message:, termination_category:, continue:, progress_signature:)
    dedupe_key = "goal:#{@goal.id}:turn:#{user_message.id}:finished"
    payload = payload_for(
      "goal_turn_finished",
      "Goal turn finished",
      continue ? "The active goal will continue." : "The goal turn stopped at a policy boundary.",
      {
        "decision" => continue ? "continue" : "stop",
        "termination_category" => termination_category,
        "progress_signature" => progress_signature,
        "dedupe_key" => dedupe_key,
        "consecutive_no_op_iterations" => @goal.consecutive_no_op_iterations.to_i,
        "consecutive_blocked_events" => @goal.consecutive_blocked_events.to_i
      }
    )
    event = ChatScopedEvent.record!(
      chat_session: @chat_session,
      source_kind: "goal_turn_finished",
      payload: payload,
      repository: @goal.repository,
      dedupe_key: dedupe_key
    )

    Rails.logger.info(
      "[ChatGoalLoop] goal_id=#{@goal.id} iteration=#{@goal.iteration_count} " \
      "termination_category=#{termination_category} decision=#{continue ? 'continue' : 'stop'} " \
      "dedupe_key=#{dedupe_key} no_op_count=#{@goal.consecutive_no_op_iterations.to_i} " \
      "blocked_count=#{@goal.consecutive_blocked_events.to_i}"
    )
    enqueue_continuation!(event) if continue && event.previously_new_record?
    event
  end

  private

  def payload_for(kind, subject, summary, work_state)
    {
      "kind" => kind,
      "severity" => "info",
      "subject" => subject,
      "summary" => summary,
      "goal" => {
        "id" => @goal.id,
        "prompt" => @goal.prompt,
        "completion_condition" => @goal.completion_condition,
        "mode_snapshot" => @goal.mode_snapshot,
        "approval_policy" => @goal.approval_policy,
        "auto_file_proposals" => @goal.auto_file_proposals?,
        "auto_submit_jobs" => @goal.auto_submit_jobs?,
        "iteration_count" => @goal.iteration_count.to_i
      },
      "work_state" => work_state.presence || {},
      "occurred_at" => Time.current.iso8601
    }
  end

  def enqueue_continuation!(event)
    return unless @goal.reload.active?
    return if @chat_session.reload.stop_requested_at?

    signature = signature_for(event)
    if blocked_boundary?(event)
      blocked_count = @goal.record_blocked_event!(signature: signature)
      if blocked_count >= ChatGoal::MAX_CONSECUTIVE_BLOCKED_EVENTS
        @goal.block!(
          reason: "repeated_blocked_state",
          details: { "signature" => signature, "event_id" => event.id }
        )
        audit_message!("Goal blocked after #{blocked_count} repeated blocked wake events.")
        return
      end
    else
      @goal.clear_blocked_events!
    end

    @goal.increment!(:iteration_count)
    @chat_session.chat_queued_messages.create!(
      content: {
        "text" => continuation_display_text(event),
        "internal_prompt" => continuation_prompt(event),
        "requested_by" => "goal",
        "source" => "goal_continuation",
        "goal_continuation" => true,
        "chat_goal_id" => @goal.id,
        "chat_scoped_event_id" => event.id,
        "iteration" => @goal.iteration_count
      }
    )
    ChatQueuedMessagePromoter.deliver_one_if_idle!(@chat_session)
  end

  def continuation_display_text(event)
    return "Goal resumed. Continuing..." if event.payload.dig("work_state", "action") == "resume"

    "Goal continuation started."
  end

  # Stored source kinds carry SOURCE_KIND_PREFIX ("goal_" + Epic#publish_goal_boundary_event kind).
  BLOCKED_SOURCE_KINDS = %w[goal_epic_blocked].freeze
  BLOCKED_WORK_STATES = %w[archived].freeze
  BLOCKED_CLOSURE_CATEGORIES = %w[gave_up cancelled].freeze

  # Decided from structured fields only: the event's source kind, the
  # work_state state, and the closure reason's registered category.
  def blocked_boundary?(event)
    return true if event.source_kind.in?(BLOCKED_SOURCE_KINDS)
    return true if event.payload.dig("work_state", "state").in?(BLOCKED_WORK_STATES)

    reason = event.payload.dig("work_state", "closure_reason")
    category = Job::ClosureReason.find(Job::ClosureReason.normalize(reason))&.category if reason.present?
    category.in?(BLOCKED_CLOSURE_CATEGORIES)
  end

  def continuation_prompt(event)
    if event.source_kind == "goal_turn_finished"
      return <<~PROMPT.strip
        Continue working toward the active goal after the previous productive turn ended normally.

        Turn boundary:
        #{JSON.pretty_generate(event.payload)}

        Take the next useful step now. If the goal is complete, call mark_goal_completed. If progress is blocked and you cannot continue without operator input or an external change, call mark_goal_blocked with a concise reason. Otherwise keep making concrete progress under the goal policy.
      PROMPT
    end

    if event.source_kind == "goal_started"
      return <<~PROMPT.strip
        Begin work immediately under the newly active goal.

        Event:
        #{JSON.pretty_generate(event.payload)}

        Decide the first useful step toward the goal and take it now. If the goal is already complete, call mark_goal_completed. If progress is blocked and you cannot continue without operator input or an external change, call mark_goal_blocked with a concise reason. Otherwise continue working under the goal policy.
      PROMPT
    end

    <<~PROMPT.strip
      Continue the active goal after this goal-linked work boundary.

      Event:
      #{JSON.pretty_generate(event.payload)}

      Decide the next useful step toward the goal. If the goal is complete, call mark_goal_completed. If progress is blocked and you cannot continue without operator input or an external change, call mark_goal_blocked with a concise reason. Otherwise continue working under the goal policy.
    PROMPT
  end

  def signature_for(event)
    [
      event.source_kind,
      event.job_id,
      event.epic_id,
      event.proposal_id,
      event.payload.dig("work_state", "state"),
      event.payload.dig("work_state", "closure_reason")
    ].compact.join(":").presence || "event:#{event.id}"
  end

  def audit_message!(text)
    @chat_session.messages.create!(
      role: "system",
      content: {
        "text" => text,
        "source" => "goal_loop",
        "chat_goal_id" => @goal.id
      }
    )
  end
end
