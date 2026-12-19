require "json"

class ChatScopedEventWakeup
  ACTIONABLE_DECISIONS = %w[respond act].freeze

  def initialize(event:, evaluator_result: nil)
    @event = event
    @chat_session = event.chat_session
    @evaluator_result = evaluator_result || event.evaluator_result || {}
  end

  def call
    decision = @evaluator_result["decision"].to_s
    if decision == "no_op"
      @event.mark_dismissed!(reason: @evaluator_result["reason"].to_s.presence || "Ambient event evaluator found no useful response.") unless @event.terminal_delivery?
      return
    end
    return unless ACTIONABLE_DECISIONS.include?(decision)
    return if @event.terminal_delivery?
    return @event.chat_wakeup if @event.delivery_state == "enqueued" && @event.has_attribute?(:chat_wakeup_id) && @event.chat_wakeup

    wakeup = nil
    ChatScopedEvent.transaction(requires_new: true) do
      locked_event = ChatScopedEvent.lock.find(@event.id)
      next if locked_event.terminal_delivery?
      next if locked_event.delivery_state == "enqueued" && locked_event.has_attribute?(:chat_wakeup_id) && locked_event.chat_wakeup

      wakeup = @chat_session.wakeups.create!(
        user: @chat_session.user,
        prompt: prompt_for(locked_event),
        fire_at: Time.current,
        metadata: metadata_for(locked_event)
      )
      attributes = { delivery_state: "enqueued" }
      attributes[:delivery_kind] = "evaluated" if locked_event.has_attribute?(:delivery_kind)
      attributes[:chat_wakeup_id] = wakeup.id if locked_event.has_attribute?(:chat_wakeup_id)
      locked_event.update!(attributes)
    end
    wakeup
  end

  private

  def prompt_for(event)
    handoff = @evaluator_result["handoff_prompt"].to_s.presence || default_handoff(event)
    <<~PROMPT.strip
      A scoped Syrus event evaluator decided this event needs a live chat turn.

      Before acting, read current Syrus state for any referenced Job, Workflow, Run, queue, repository, user, or process, unless the chat's owner has told you otherwise. The event data below may be stale.

      Evaluator handoff:
      #{handoff}

      Scoped event:
      #{JSON.pretty_generate(event.payload)}

      Evaluator decision:
      #{JSON.pretty_generate(@evaluator_result)}
    PROMPT
  end

  def default_handoff(event)
    "Review the event, verify current state, and provide the appropriate update or recommended action."
  end

  def metadata_for(event)
    {
      "source" => "scoped_event_wakeup",
      "kind" => "scoped_event_evaluator_handoff",
      "scoped_event_wakeup" => true,
      "scoped_event_id" => event.id,
      "scoped_event" => event.payload.merge("scoped_event_id" => event.id),
      "evaluator_decision" => @evaluator_result
    }
  end
end
