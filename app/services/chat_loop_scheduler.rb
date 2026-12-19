class ChatLoopScheduler
  def self.schedule!(chat_loop, immediate: false) = new(chat_loop).schedule!(immediate: immediate)
  def self.fire!(chat_loop) = new(chat_loop).fire!

  def initialize(chat_loop)
    @chat_loop = chat_loop
  end

  def schedule!(immediate: false)
    @chat_loop.reload
    return unless @chat_loop.active?

    if @chat_loop.immediate? || immediate
      fire!
    else
      fire_at = Time.current + @chat_loop.interval_seconds.seconds
      @chat_loop.update!(next_fire_at: fire_at)
      ChatLoopFireJob.set(wait_until: fire_at).perform_later(@chat_loop.id, fire_at.iso8601(6))
    end
  end

  def fire!
    should_promote = false
    next_fire = nil
    ApplicationRecord.transaction do
      chat = ChatSession.lock.find(@chat_loop.chat_session_id)
      loop_record = ChatLoop.lock.find(@chat_loop.id)
      return false unless loop_record.active?
      return expire!(loop_record) if loop_record.expired? || loop_record.iteration_count >= loop_record.max_iterations
      return complete_unavailable!(loop_record) if chat.deleted?

      unless loop_record.pending_iteration? || loop_record.turn_in_flight?
        iteration = loop_record.iteration_count + 1
        chat.chat_queued_messages.create!(content: iteration_content(loop_record, iteration))
        loop_record.update!(pending_iteration: true, iteration_count: iteration, last_fired_at: Time.current, next_fire_at: nil)
        should_promote = true
      end

      if loop_record.periodic?
        next_fire = Time.current + loop_record.interval_seconds.seconds
        loop_record.update!(next_fire_at: next_fire)
      end
    end

    ChatLoopFireJob.set(wait_until: next_fire).perform_later(@chat_loop.id, next_fire.iso8601(6)) if next_fire
    ChatQueuedMessagePromoter.deliver_one_if_idle!(@chat_loop.chat_session) if should_promote
    true
  end

  private

  def expire!(loop_record)
    loop_record.complete!(reason: "safety_limit_reached")
    false
  end

  def complete_unavailable!(loop_record)
    loop_record.complete!(reason: "chat_unavailable")
    false
  end

  def iteration_content(loop_record, iteration)
    cadence = loop_record.immediate? ? "immediate after each completed iteration" : "every #{loop_record.interval_seconds} seconds"
    {
      "text" => "Loop iteration #{iteration} started.",
      "internal_prompt" => <<~PROMPT.strip,
        This is an automatic chat loop iteration.

        Original loop prompt:
        #{loop_record.prompt}

        Loop id: #{loop_record.id}
        Iteration: #{iteration}
        Cadence: #{cadence}

        Follow the original prompt now unless the chat's owner has told you otherwise. Call stop_loop with loop_id=#{loop_record.id} when the work is complete or continued execution is no longer useful.
      PROMPT
      "requested_by" => "loop", "source" => "chat_loop_iteration",
      "chat_loop_id" => loop_record.id, "loop_iteration" => iteration,
      "original_prompt" => loop_record.prompt, "cadence" => loop_record.cadence
    }
  end
end
