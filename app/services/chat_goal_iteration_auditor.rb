class ChatGoalIterationAuditor
  def self.after_turn!(chat_session:, user_message:, termination_category: "completed")
    new(chat_session: chat_session, user_message: user_message, termination_category: termination_category).after_turn!
  end

  def initialize(chat_session:, user_message:, termination_category:)
    @chat_session = chat_session
    @user_message = user_message
    @termination_category = termination_category
  end

  def after_turn!
    goal_continuation_contents.each { |content| audit_goal_continuation!(content) }
  end

  private

  def audit_goal_continuation!(content)
    goal = ChatGoal.find_by(id: content["chat_goal_id"])
    return unless goal

    unless goal.active?
      return record_boundary!(goal, continue: false, signature: "goal_status:#{goal.status}")
    end

    unless @termination_category == "completed"
      return record_boundary!(goal, continue: false, signature: "termination:#{@termination_category}")
    end

    signature = work_signature(goal)
    if progress_since_turn?(goal)
      goal.record_progress!(signature: signature)
      return record_boundary!(goal, continue: true, signature: signature)
    end

    count = goal.record_no_op_iteration!(signature: signature)
    if count < ChatGoal::MAX_CONSECUTIVE_NO_OP_ITERATIONS
      return record_boundary!(goal, continue: true, signature: signature)
    end

    goal.block!(
      reason: "max_consecutive_no_op_iterations",
      details: {
        "iterations" => count,
        "signature" => signature,
        "message_id" => @user_message.id
      }
    )
    @chat_session.messages.create!(
      role: "system",
      content: {
        "text" => "Goal blocked after #{count} continuation turns made no provenance-linked progress.",
        "source" => "goal_loop",
        "chat_goal_id" => goal.id
      }
    )
    record_boundary!(goal, continue: false, signature: signature)
  end

  def goal_continuation_contents
    content = @user_message&.content
    return [] unless content.is_a?(Hash)
    return [ content ] if goal_continuation_content?(content)

    Array(content["notices"]).filter_map do |notice|
      notice_content = notice.is_a?(Hash) ? notice["content"] : nil
      notice_content if goal_continuation_content?(notice_content)
    end
  end

  def goal_continuation_content?(content)
    content.is_a?(Hash) && content["goal_continuation"] == true
  end

  def progress_since_turn?(goal)
    since = @user_message.created_at || Time.current
    assistant_progress_since?(since) ||
      @chat_session.proposals.where(chat_goal_id: goal.id).where("created_at > ?", since).exists? ||
      Job.where(chat_goal_id: goal.id).where("created_at > ? OR updated_at > ?", since, since).exists? ||
      Epic.where(chat_goal_id: goal.id).where("created_at > ? OR updated_at > ?", since, since).exists?
  end

  def assistant_progress_since?(since)
    messages = @chat_session.messages.where("created_at > ?", since)
    return true if messages.where(role: %w[tool_use tool_result]).exists?

    messages.where(role: "assistant").any? { |message| substantive_assistant_content?(message.content) }
  end

  def substantive_assistant_content?(content)
    return content["text"].present? || content["tool_calls"].present? if content.is_a?(Hash)
    return false unless content.is_a?(Array)

    content.any? do |block|
      block.is_a?(Hash) && (block["type"] == "text" ? block["text"].present? : block["type"] == "tool_use")
    end
  end

  def work_signature(goal)
    [
      @chat_session.messages.where(role: %w[assistant tool_use tool_result]).where("created_at > ?", @user_message.created_at).maximum(:id),
      @chat_session.proposals.where(chat_goal_id: goal.id).maximum(:updated_at)&.to_i,
      Job.where(chat_goal_id: goal.id).maximum(:updated_at)&.to_i,
      Epic.where(chat_goal_id: goal.id).maximum(:updated_at)&.to_i
    ].compact.join(":").presence || "goal:#{goal.id}:empty"
  end

  def record_boundary!(goal, continue:, signature:)
    ChatGoalWakeup.publish_iteration!(
      goal: goal,
      user_message: @user_message,
      termination_category: @termination_category,
      continue: continue,
      progress_signature: signature
    )
  end
end
