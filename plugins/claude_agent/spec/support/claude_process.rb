module ClaudeProcess
  # Keep the real runner and intercept only Claude CLI execution.
  def stub_claude_process(result: nil, lines: [], &on_run)
    allow(ProcessRunner.backend).to receive(:run).and_wrap_original do |original, request|
      next original.call(request) unless request.command.first == "claude"

      lines.each { |line| request.on_output_line.call(line) }
      on_run&.call(request)
      result || ProcessRunner::Result.new(
        exit_status: 0, timed_out: false, stopped: false, silent_timed_out: false,
        operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
      )
    end
  end
end
