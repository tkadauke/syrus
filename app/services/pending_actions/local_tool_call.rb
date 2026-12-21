module PendingActions
  class LocalToolCall < Base
    action_key "local_tool_call"
    requires_chat_session!

    ALLOWED_TOOLS = %w[run_command write_file].freeze
    PRESENTATION_LABELS = {
      "run_command" => "Run local command",
      "write_file" => "Write local file"
    }.freeze
    DETAIL_BUILDERS = {
      "run_command" => ->(arguments) { arguments["command"].to_s },
      "write_file" => lambda { |arguments|
        path = arguments["path"].to_s
        bytes = arguments["content"].to_s.bytesize
        "#{path} (#{bytes} bytes)"
      }
    }.freeze

    def execute
      raise ArgumentError, "local_tool_call is only available in Local Mode" unless chat_session.local?
      validate_execution_scope!

      response = Mcp::Tools::LocalToolDispatch.execute_now(
        payload.fetch("tool_name"),
        payload.fetch("arguments"),
        chat_session: chat_session
      )
      raise ArgumentError, response.content.first[:text].to_s if response.error?

      grant_session_authority
      nil
    end

    def execution_label
      "Running Local Mode #{tool_label}..."
    end

    def validate_payload(errors)
      errors.add(:payload, "tool_name is required") unless payload["tool_name"].present?
      errors.add(:payload, "tool_name is not confirmable") if payload["tool_name"].present? && !ALLOWED_TOOLS.include?(payload["tool_name"].to_s)
      errors.add(:payload, "arguments must be an object") unless payload["arguments"].is_a?(Hash)
      errors.add(:payload, "daemon_session_id is required") unless payload["daemon_session_id"].present?
      errors.add(:payload, "turn_message_id is required") unless payload["turn_message_id"].present?
      errors.add(:payload, "turn_author_id is required") unless payload["turn_author_id"].present?
    end

    def action_detail
      "#{payload["tool_name"]}: #{detail_text}"
    end

    def presentation_label
      PRESENTATION_LABELS.fetch(payload["tool_name"].to_s, "Run Local Mode tool")
    end

    def presentation_detail
      [ workspace_label, detail_text.presence ].compact.join(": ").presence
    end

    private

    def validate_execution_scope!
      session = chat_session.local_daemon_session
      unless session && session.id == payload["daemon_session_id"].to_i &&
          session.connection_id == payload["daemon_connection_id"] &&
          session.daemon_workspace_root == payload["workspace_root"] &&
          session.daemon_repo == payload["workspace_repo"] &&
          session.daemon_branch == payload["workspace_branch"]
        raise ArgumentError, "The confirmed Local Mode daemon or workspace changed; request a new confirmation."
      end

      turn_message = chat_session.messages.find_by(id: payload["turn_message_id"])
      unless turn_message&.role == "user" &&
          turn_message.sender_user_id == chat_session.user_id &&
          turn_message.sender_user_id == payload["turn_author_id"].to_i
        raise ArgumentError, "Local Mode tools can run only for a turn started by the chat owner."
      end
    end

    # Confirming also covers the same normalized call for the rest of this chat
    # session, unless the request asked for exact-invocation authority only or
    # the call has effects a session lease may not cover.
    def grant_session_authority
      Permissions::LocalModeAuthorization.grant_after_confirmation(
        chat_session:, tool_name: payload.fetch("tool_name"), arguments:, source: @action,
        duration: payload["authority_duration"].presence || :chat_session
      )
    rescue ArgumentError, ActiveRecord::RecordInvalid => error
      Rails.logger.warn("Local Mode session authority not granted: #{error.message}")
    end

    def arguments
      payload["arguments"].to_h
    end

    def tool_label
      payload["tool_name"].to_s.humanize(capitalize: false)
    end

    def detail_text
      DETAIL_BUILDERS[payload["tool_name"].to_s]&.call(arguments)
    end

    def workspace_label
      payload["workspace_root"].presence || payload["workspace_repo"].presence
    end
  end
end
