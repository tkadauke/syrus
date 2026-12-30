class ChatTurnLiveness
  def self.failed_chat_turn_job_errors_for(turn_identities)
    identities = turn_identities.compact
    return {} if identities.empty?

    identity_to_chat_id = identities.to_h { |chat_id, message_id| [ [ chat_id.to_i, message_id.to_i ], chat_id ] }
    failed_chat_turn_job_rows(identities.values).each_with_object({}) do |(arguments, error), errors|
      values = job_argument_values(arguments)
      chat_id = identity_to_chat_id[values.first(2).map(&:to_i)]
      errors[chat_id] ||= normalize_error(error) if chat_id
    end
  rescue ActiveRecord::StatementInvalid, NameError
    {}
  end

  def self.chat_session_for_workdir(workdir)
    ChatSession.find_by(workspace_path: workdir) || chat_session_from_default_workdir(workdir)
  end

  def self.chat_session_from_default_workdir(workdir)
    path = Pathname.new(workdir.to_s)
    return unless path.basename.to_s.match?(/\A\d+\z/)
    return unless path.dirname.basename.to_s == "chat-workspaces"

    ChatSession.find_by(id: path.basename.to_s)
  end
  private_class_method :chat_session_from_default_workdir

  def initialize(chat_session)
    @chat_session = chat_session
  end

  def turn_message
    return @turn_message if defined?(@turn_message)

    @turn_message = @chat_session.messages.active.find_by(id: @chat_session.current_turn_message_id)
  end

  def live_agent_process?
    message = turn_message
    return false unless message

    SpawnedProcess.live_agent
                  .where(chat_session_id: @chat_session.id)
                  .any? { |process| process_for_turn?(process, message) }
  end

  # `except_job_id:` is the ActiveJob id of the ChatTurnJob asking. A retry
  # runs the crashed turn's message again as a new job, and that job's own
  # claimed execution would otherwise count as the turn still being live, so
  # every retry refused itself. Any other job for the message still counts,
  # including a duplicate delivery of it.
  def pending_chat_turn_job?(except_job_id: nil)
    message = turn_message
    return false unless message

    active_chat_turn_job_arguments.any? do |arguments|
      chat_turn_job_for_message?(arguments, @chat_session.id, message.id) &&
        (except_job_id.nil? || self.class.job_payload_id(arguments) != except_job_id.to_s)
    end
  end

  # Whether a ChatTurnJob other than `except_job_id` (an ActiveJob id) is still
  # queued or running for this chat, for any of its messages.
  def other_chat_turn_job?(except_job_id: nil)
    active_chat_turn_job_arguments.any? do |arguments|
      job_argument_values(arguments).first.to_i == @chat_session.id &&
        (except_job_id.nil? || self.class.job_payload_id(arguments) != except_job_id.to_s)
    end
  end

  def failed_chat_turn_job_error
    message = turn_message
    return unless message

    self.class.failed_chat_turn_job_errors_for(@chat_session.id => message.id)[@chat_session.id]
  end

  private

  def process_for_turn?(process, message)
    recorded_message_id = process.resource_attribution&.fetch("chat_turn_message_id", nil)
    return recorded_message_id.to_i == message.id if recorded_message_id.present?

    process.started_at >= message.created_at
  end

  def active_chat_turn_job_arguments
    [
      SolidQueue::ReadyExecution,
      SolidQueue::ClaimedExecution,
      SolidQueue::BlockedExecution
    ].flat_map do |execution_class|
      execution_class
        .joins(:job)
        .where(solid_queue_jobs: { class_name: "ChatTurnJob", finished_at: nil })
        .pluck("solid_queue_jobs.arguments")
    rescue ActiveRecord::StatementInvalid
      []
    end
  rescue NameError
    []
  end

  def self.failed_chat_turn_job_rows(message_ids)
    connection = SolidQueue::Job.connection
    quoted_ids = message_ids.map { |id| connection.quote(id) }.join(", ")
    SolidQueue::FailedExecution
      .joins(:job)
      .where(solid_queue_jobs: { class_name: "ChatTurnJob", finished_at: nil })
      .where("JSON_EXTRACT(solid_queue_jobs.arguments, '$.arguments[1]') IN (#{quoted_ids})")
      .order("solid_queue_failed_executions.created_at DESC")
      .pluck("solid_queue_jobs.arguments", "solid_queue_failed_executions.error")
  end
  private_class_method :failed_chat_turn_job_rows

  def chat_turn_job_for_message?(arguments, chat_id, message_id)
    values = job_argument_values(arguments)
    return false if values.length < 2

    values[0].to_i == chat_id.to_i && values[1].to_i == message_id.to_i
  end

  def self.job_argument_values(arguments)
    payload = if arguments.respond_to?(:dig)
      arguments
    else
      JSON.parse(arguments.to_s)
    end

    Array(payload&.dig("arguments") || payload&.dig(:arguments))
  rescue JSON::ParserError
    []
  end

  def self.job_payload_id(arguments)
    payload = arguments.respond_to?(:dig) ? arguments : JSON.parse(arguments.to_s)
    (payload&.dig("job_id") || payload&.dig(:job_id)).to_s
  rescue JSON::ParserError
    ""
  end

  def self.normalize_error(error)
    error.respond_to?(:to_h) ? error.to_h.stringify_keys : JSON.parse(error.to_s)
  rescue JSON::ParserError
    { "message" => error.to_s }
  end
  private_class_method :job_argument_values, :normalize_error

  def job_argument_values(arguments) = self.class.send(:job_argument_values, arguments)
end
