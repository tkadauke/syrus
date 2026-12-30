# Speak the child process protocol while keeping the real channel, claim and
# runner API. A child that exits after start leaves an interrupted run.
module MonitorProcess
  def stub_monitor_process(&child)
    allow(Syrus::Host::ProcessRunner).to receive(:new).and_wrap_original do |original, **options|
      runner = original.call(**options)
      if options.dig(:env, "MONITOR_IN")
        allow(runner).to receive(:run) do
          child.call(options)
          ProcessRunner::Result.new(exit_status: 0, timed_out: false, stopped: false, silent_timed_out: false,
            operator_killed: false, aliveness_failed: false, duration_s: 0, spawned_process_id: nil)
        end
      end
      runner
    end
  end

  def start_monitor_process(options)
    options.fetch(:on_output_line).call(JSON.generate(id: 1, op: "start", args: {}))
  end
end
