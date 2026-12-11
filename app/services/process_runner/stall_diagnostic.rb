class ProcessRunner
  # Describes a command that has gone quiet, once, before anything kills it.
  #
  # The silent timeout only says "nothing was printed for N minutes". When a
  # test suite hangs, the useful facts are which process is stuck and on what
  # line, and those are gone once the process is killed. So after `after`
  # seconds of silence this writes a process-tree snapshot into the command's
  # output, then asks every cooperating descendant to dump its own state.
  #
  # Cooperation is opt-in per process, through a directory the command
  # inherits as SYRUS_STALL_DIAGNOSTICS_DIR (see
  # Syrus::Plugin::Ecosystem::StallDiagnosticsPlan): a process registers by
  # writing `<pid>.ready` holding the signal it handles, and answers by
  # writing `<pid>.dump`. Only registered processes that are still
  # descendants of the command are signalled, so a process that installed no
  # handler is never sent a signal whose default action would kill it.
  #
  # Everything it writes goes through the runner's output callback directly,
  # not through the child's pipe, so a diagnostic never counts as activity
  # and never postpones the silent timeout.
  class StallDiagnostic
    ENV_KEY = "SYRUS_STALL_DIAGNOSTICS_DIR".freeze
    SIGNALS = %w[URG USR1 USR2 QUIT].freeze
    DUMP_WAIT_SECONDS = 15
    DUMP_LIMIT_BYTES = 256 * 1024

    attr_reader :after, :dir

    # `after`: seconds of silence before the diagnostic runs.
    def initialize(after:, snapshot: ProcessTreeSnapshot, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @after = after.to_f
      @snapshot = snapshot
      @clock = clock
      @dir = Dir.mktmpdir("syrus-stall-")
      @state = :watching
      @emitted_dumps = Set.new
    end

    def env = { ENV_KEY => @dir }

    def fired? = @state != :watching

    # Called on every tick of the runner's output loop. `silent_since` is the
    # monotonic time of the last output; `emit` writes to the command's log.
    def poll(root_pid:, silent_since:, emit:)
      case @state
      when :watching
        start(root_pid) if silent_since && @clock.call - silent_since >= @after
      when :collecting
        collect(emit)
      end
    end

    def cleanup
      @worker&.kill
      FileUtils.rm_rf(@dir)
    end

    private

    def start(root_pid)
      @state = :collecting
      silence = @after.round
      @worker = Thread.new do
        Thread.current.report_on_exception = false
        snapshot = @snapshot.capture(root_pid)
        signalled = signal_registered(root_pid)
        header = "\n[syrus] no output for #{silence}s; describing the stalled processes.\n"
        footer = signalled.any? ? "[syrus] asked #{signalled.map { |pid, sig| "#{pid} (SIG#{sig})" }.join(', ')} for a stack dump.\n" :
          "[syrus] no process registered a stack-dump handler.\n"
        { text: header + snapshot + footer, signalled: signalled.keys }
      end
    end

    def collect(emit)
      if @report.nil?
        return if @worker.alive?

        @report = @worker.value
        @dump_deadline = @clock.call + DUMP_WAIT_SECONDS
        emit.call(@report[:text])
      end

      @report[:signalled].each do |pid|
        next if @emitted_dumps.include?(pid)

        text = read_dump(pid) or next
        @emitted_dumps << pid
        emit.call("[syrus] stack dump from #{pid}:\n#{text}#{"\n" unless text.end_with?("\n")}")
      end
      finish(emit) if @emitted_dumps.size == @report[:signalled].size || @clock.call >= @dump_deadline
    rescue StandardError => e
      @state = :done
      emit.call("[syrus] stall diagnostic failed: #{e.class}: #{e.message}\n")
    end

    def finish(emit)
      missing = @report[:signalled] - @emitted_dumps.to_a
      emit.call("[syrus] no stack dump from #{missing.join(', ')} within #{DUMP_WAIT_SECONDS}s.\n") if missing.any?
      @state = :done
    end

    # Signals only processes that registered and are still our descendants:
    # a registration file outlives its process, and a recycled pid must not
    # receive a signal meant for someone else.
    def signal_registered(root_pid)
      family = descendant_pids(root_pid)
      Dir.glob(File.join(@dir, "*.ready")).each_with_object({}) do |path, signalled|
        pid = File.basename(path, ".ready").to_i
        signal = File.read(path).strip.delete_prefix("SIG").upcase
        next unless pid.positive? && family.include?(pid) && SIGNALS.include?(signal)

        Process.kill(signal, pid)
        signalled[pid] = signal
      rescue SystemCallError
        next
      end
    end

    def descendant_pids(root_pid)
      parents = parent_map
      parents.keys.select do |pid|
        cursor = pid
        seen = 0
        cursor = parents[cursor] while cursor && cursor != root_pid && (seen += 1) < 64
        cursor == root_pid
      end.to_set << root_pid
    end

    def parent_map
      if File.directory?("/proc/self")
        Dir.children("/proc").each_with_object({}) do |entry, map|
          next unless entry.match?(/\A\d+\z/)

          stat = File.read("/proc/#{entry}/stat")
          map[entry.to_i] = stat[(stat.rindex(")") + 2)..].split[1].to_i
        rescue SystemCallError
          next
        end
      else
        ProcessTreeSnapshot.ps_rows("comm=").to_h { |pid, ppid, _| [ pid, ppid ] }
      end
    end

    def read_dump(pid)
      path = File.join(@dir, "#{pid}.dump")
      return nil unless File.exist?(path)

      text = File.binread(path, DUMP_LIMIT_BYTES).scrub
      text.empty? ? nil : text
    rescue SystemCallError
      nil
    end
  end
end
