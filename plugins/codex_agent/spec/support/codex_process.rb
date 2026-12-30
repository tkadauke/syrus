# Run the real invocation and ProcessRunner up to the execution boundary.
module CodexProcess
  def stub_codex_process(lines: [], output: nil, exit_status: 0, result: nil, &on_start)
    allow(ProcessRunner.backend).to receive(:run).and_wrap_original do |original, request|
      next original.call(request) unless request.command.first == "codex"

      on_start&.call(request)
      request.on_output_chunk.call(output) if output
      lines.each { |line| request.on_output_line.call(line.is_a?(String) ? line : line.to_json) }
      result || ProcessRunner::Result.new(
        exit_status: exit_status, timed_out: false, stopped: false, silent_timed_out: false,
        operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil
      )
    end
  end

  def run_codex_events(*lines, log_sink: ->(*, **) { }, model: nil)
    Dir.mktmpdir do |home|
      stub_codex_process(lines: lines)
      CodexInvocation.new(home, prompt: "P", api_key: "sk-test", codex_home: home, log_sink:, model:).run
    end
  end
end
