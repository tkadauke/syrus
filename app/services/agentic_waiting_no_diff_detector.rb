class AgenticWaitingNoDiffDetector
  BACKGROUND_TOOL_NAMES = %w[Bash command_execution Monitor].freeze

  SHELL_POLL_TOOL_NAMES = %w[BashOutput].freeze
  SHELL_KILL_TOOL_NAMES = %w[KillShell KillBash].freeze
  SHELL_ID_RESULT_PATTERN = /\bID:\s*([\w-]+)/
  SHELL_STATUS_RESULT_PATTERN = %r{<status>\s*(\w+)\s*</status>}
  FINISHED_SHELL_STATUSES = %w[completed failed killed].freeze

  def self.detect?(run) = new(run).detect?

  def initialize(run)
    @run = run
  end

  def detect?
    return false if transcript.blank?

    schedule_wakeup_used? || background_work_pending?
  end

  private

  attr_reader :run

  def transcript
    @transcript ||= run.reload.provider_session&.transcript_jsonl.to_s
  end

  def events
    @events ||= ClaudeTranscript.new(transcript).events.to_a
  end

  def tool_uses
    events.select { |event| event.kind == :tool_use }
  end

  def tool_events
    events.select { |event| event.kind.in?([ :tool_use, :tool_result ]) }
  end

  def schedule_wakeup_used?
    tool_events.any? { |event| event.data[:name].to_s.match?(/schedule_wakeup|ScheduleWakeup/i) }
  end

  # A background command is pending unless the transcript shows it finish.
  # Claude returns a shell id immediately, so a missing result proves nothing;
  # a shell counts as finished only once a later BashOutput reports a terminal
  # status or a KillShell targeting it returns a successful result. Backgrounded commands that carry no
  # trackable id (Codex, `nohup`, `&`) have no completion event at all.
  def background_work_pending?
    background_starts.any? { |start| pending_background_start?(start) }
  end

  def background_starts
    tool_uses.select do |event|
      name = event.data[:name].to_s
      next false unless BACKGROUND_TOOL_NAMES.include?(name) || name.end_with?("command_execution")

      input = event.data[:input]
      background_flag?(input) || background_shell_command?(command_text(input))
    end
  end

  def pending_background_start?(start)
    shell_id = shell_id_for(start)
    shell_id.nil? || !finished_shell_ids.include?(shell_id)
  end

  def shell_id_for(start)
    result = tool_results_by_use_id[start.data[:id]]
    return nil unless result

    result_text(result).match(SHELL_ID_RESULT_PATTERN)&.captures&.first
  end

  def finished_shell_ids
    @finished_shell_ids ||= tool_uses.flat_map do |event|
      name = event.data[:name].to_s
      id = shell_id_from_input(event.data[:input])
      next [] if id.blank?

      if SHELL_KILL_TOOL_NAMES.include?(name)
        successful_result?(tool_results_by_use_id[event.data[:id]]) ? [ id ] : []
      elsif SHELL_POLL_TOOL_NAMES.include?(name)
        result = tool_results_by_use_id[event.data[:id]]
        next [] unless successful_result?(result)

        status = result_text(result).match(SHELL_STATUS_RESULT_PATTERN)&.captures&.first
        FINISHED_SHELL_STATUSES.include?(status.to_s.downcase) ? [ id ] : []
      else
        []
      end
    end
  end

  def successful_result?(result)
    result.present? && !result.data[:error]
  end

  def shell_id_from_input(input)
    return nil unless input.respond_to?(:[])

    (input["bash_id"] || input["shell_id"] || input[:bash_id] || input[:shell_id]).to_s.presence
  end

  def tool_results_by_use_id
    @tool_results_by_use_id ||= events
      .select { |event| event.kind == :tool_result }
      .index_by { |event| event.data[:tool_use_id] }
  end

  def result_text(result)
    content = result&.data&.dig(:content)
    return content.to_s unless content.is_a?(Array)

    content.map { |part| part.is_a?(Hash) ? part["text"] || part[:text] : part }.join("\n")
  end

  def background_flag?(input)
    return false unless input.respond_to?(:[])

    input["run_in_background"] == true ||
      input[:run_in_background] == true ||
      input["background"] == true ||
      input[:background] == true
  end

  def command_text(input)
    return "" unless input.respond_to?(:[])

    input["command"].presence ||
      input[:command].presence ||
      input["cmd"].presence ||
      input[:cmd].presence ||
      ""
  end

  def background_shell_command?(command)
    text = command.to_s
    text.match?(/(?:^|[;&|]\s*)(?:nohup|setsid)\b/i) ||
      text.match?(/\b(?:disown|tmux|screen)\b/i) ||
      text.match?(/(?:^|[^&>])&(?![>&])/)
  end
end
