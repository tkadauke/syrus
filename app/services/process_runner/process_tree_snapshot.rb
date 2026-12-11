class ProcessRunner
  # A plain-text description of one process and its descendants, for the log
  # of a command that has gone quiet. It answers the questions an operator
  # otherwise has to exec into the worker for: which process is still running,
  # whether it is spinning or blocked (CPU and wakeup rates over a short
  # sample, kernel wait channel), whether it waits on a child or a pipe, and
  # what files it holds.
  #
  # Linux reads /proc. Elsewhere it falls back to `ps`, which gives the tree,
  # state and CPU but not wakeups or open files.
  class ProcessTreeSnapshot
    PROC_ROOT = "/proc".freeze
    MAX_PROCESSES = 64
    MAX_FDS = 24
    CMDLINE_LIMIT = 240

    Sample = Data.define(:pid, :ppid, :state, :comm, :ticks, :switches)

    def self.capture(root_pid, sample_seconds: 1.0, proc_root: PROC_ROOT)
      new(root_pid, sample_seconds:, proc_root:).capture
    end

    def initialize(root_pid, sample_seconds:, proc_root:)
      @root_pid = Integer(root_pid)
      @sample_seconds = sample_seconds
      @proc_root = proc_root
    end

    def capture
      return capture_from_ps unless File.directory?(File.join(@proc_root, "self"))

      before = descendants(samples)
      return "process #{@root_pid} has exited\n" if before.empty?

      sleep @sample_seconds
      after = samples.slice(*before.keys)
      describe(before, after)
    rescue StandardError => e
      "process tree snapshot failed: #{e.class}: #{e.message}\n"
    end

    private

    def describe(before, after)
      lines = [ "process tree under #{@root_pid} (CPU and wakeups sampled over #{@sample_seconds}s):" ]
      ordered(before).first(MAX_PROCESSES).each do |pid, depth|
        first = before.fetch(pid)
        last = after[pid]
        indent = "  " * (depth + 1)
        lines << "#{indent}pid #{pid} #{state_name(last&.state || first.state)} #{rates(first, last)} wchan=#{wchan(pid)} " \
          "threads=#{thread_count(pid)} #{cmdline(pid) || first.comm}"
        fds = open_files(pid)
        lines << "#{indent}  fds: #{fds.join(', ')}" if fds.any?
      end
      lines << "  (#{before.size - MAX_PROCESSES} more processes not shown)" if before.size > MAX_PROCESSES
      lines.join("\n") + "\n"
    end

    def rates(first, last)
      return "exited-during-sample" unless last

      hz = 100.0
      cpu = ((last.ticks - first.ticks) / hz / @sample_seconds * 100).round
      wakeups = ((last.switches - first.switches) / @sample_seconds).round
      "cpu=#{cpu}% wakeups=#{wakeups}/s"
    end

    def ordered(by_pid)
      children = by_pid.values.group_by(&:ppid)
      walk = lambda do |pid, depth|
        [ [ pid, depth ] ] + Array(children[pid]).sort_by(&:pid).flat_map { |child| walk.call(child.pid, depth + 1) }
      end
      walk.call(@root_pid, 0)
    end

    def descendants(all)
      kept = {}
      frontier = [ @root_pid ]
      by_parent = all.values.group_by(&:ppid)
      until frontier.empty?
        pid = frontier.shift
        sample = all[pid] or next
        next if kept.key?(pid)

        kept[pid] = sample
        frontier.concat(Array(by_parent[pid]).map(&:pid))
      end
      kept
    end

    def samples
      Dir.children(@proc_root).each_with_object({}) do |entry, by_pid|
        next unless entry.match?(/\A\d+\z/)

        sample = read_sample(entry.to_i)
        by_pid[sample.pid] = sample if sample
      end
    end

    # /proc/<pid>/stat: the command name is parenthesised and may itself hold
    # spaces or parentheses, so fields are read after the last ")".
    def read_sample(pid)
      stat = File.read(File.join(@proc_root, pid.to_s, "stat"))
      close = stat.rindex(")")
      comm = stat[(stat.index("(") + 1)...close]
      fields = stat[(close + 2)..].split
      Sample.new(pid:, ppid: fields[1].to_i, state: fields[0], comm:,
        ticks: fields[11].to_i + fields[12].to_i, switches: context_switches(pid))
    rescue SystemCallError, NoMethodError
      nil
    end

    def context_switches(pid)
      File.foreach(File.join(@proc_root, pid.to_s, "status")).sum do |line|
        line.start_with?("voluntary_ctxt_switches", "nonvoluntary_ctxt_switches") ? line.split.last.to_i : 0
      end
    rescue SystemCallError
      0
    end

    def wchan(pid)
      value = File.read(File.join(@proc_root, pid.to_s, "wchan")).strip
      value.empty? || value == "0" ? "-" : value
    rescue SystemCallError
      "?"
    end

    def thread_count(pid)
      Dir.children(File.join(@proc_root, pid.to_s, "task")).size
    rescue SystemCallError
      "?"
    end

    def cmdline(pid)
      raw = File.binread(File.join(@proc_root, pid.to_s, "cmdline"))
      text = raw.tr("\0", " ").strip.scrub
      return nil if text.empty?

      text.length > CMDLINE_LIMIT ? "#{text[0, CMDLINE_LIMIT]}..." : text
    rescue SystemCallError
      nil
    end

    def open_files(pid)
      dir = File.join(@proc_root, pid.to_s, "fd")
      entries = Dir.children(dir).sort_by(&:to_i).filter_map do |fd|
        "#{fd}->#{File.readlink(File.join(dir, fd))}"
      rescue SystemCallError
        nil
      end
      entries.size > MAX_FDS ? entries.first(MAX_FDS) + [ "(#{entries.size - MAX_FDS} more)" ] : entries
    rescue SystemCallError
      []
    end

    STATE_NAMES = {
      "R" => "running", "S" => "sleeping", "D" => "disk-wait", "Z" => "zombie",
      "T" => "stopped", "t" => "traced", "I" => "idle"
    }.freeze

    def state_name(code) = STATE_NAMES.fetch(code, code)

    # Every process on the host as [pid, ppid, rest-of-row] from `ps`, where
    # there is no /proc. Through ProcessRunner like any other launch, but
    # with no kind: a diagnostic of a diagnosed process records nothing.
    def self.ps_rows(columns = "stat=,%cpu=,wchan=,command=")
      capture = ProcessRunner.new(
        env: { "PATH" => ENV.fetch("PATH", "/usr/bin:/bin") }, command: [ "ps", "-A", "-o", "pid=,ppid=,#{columns}" ],
        mounts: ProcessRunner.probe_mounts, network: "prepare", timeout: 10
      ).capture
      raise "ps exited #{capture.result.exit_status}" unless capture.success?

      capture.stdout.lines.filter_map do |line|
        pid, ppid, rest = line.strip.split(/\s+/, 3)
        [ pid.to_i, ppid.to_i, rest.to_s ] if pid&.match?(/\A\d+\z/)
      end
    end

    def capture_from_ps
      rows = self.class.ps_rows.to_h do |pid, ppid, rest|
        stat, cpu, wchan, command = rest.split(/\s+/, 4)
        [ pid, { ppid:, line: "pid #{pid} stat=#{stat} cpu=#{cpu}% wchan=#{wchan} #{command.to_s[0, CMDLINE_LIMIT]}" } ]
      end
      by_parent = rows.group_by { |_pid, row| row[:ppid] }
      lines = [ "process tree under #{@root_pid} (from ps):" ]
      walk = lambda do |pid, depth|
        row = rows[pid] or return
        lines << "#{'  ' * (depth + 1)}#{row[:line]}"
        Array(by_parent[pid]).map(&:first).sort.each { |child| walk.call(child, depth + 1) }
      end
      walk.call(@root_pid, 0)
      return "process #{@root_pid} has exited\n" if lines.size == 1

      lines.first(MAX_PROCESSES + 1).join("\n") + "\n"
    rescue StandardError => e
      "process tree snapshot unavailable: #{e.message}\n"
    end
  end
end
