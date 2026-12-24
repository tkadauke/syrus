require "socket"
require_relative "errors"

module Ios
  module Simulator
    # Owns one `idb_companion` process per booted device: start, health check,
    # stop. The companion serves idb's gRPC API on a local port; every idb
    # client call for that device targets it with `--companion`.
    #
    # Process control and the health probe are injected so specs never spawn
    # anything.
    class CompanionManager
      Entry = Data.define(:udid, :pid, :port)

      DEFAULT_START_TIMEOUT = 20
      COMPANION_CEILING = 7 * 24 * 60 * 60

      def initialize(companion_path: "idb_companion", spawner: nil, killer: nil, liveness: nil,
                     health_check: nil, port_allocator: nil, sleeper: nil, start_timeout: DEFAULT_START_TIMEOUT)
        @companion_path = companion_path
        @spawner = spawner || method(:spawn_process)
        @killer = killer || method(:kill_process)
        @liveness = liveness || method(:process_alive?)
        @health_check = health_check || method(:port_open?)
        @port_allocator = port_allocator || method(:free_port)
        @sleeper = sleeper || ->(seconds) { sleep(seconds) }
        @start_timeout = start_timeout
        @entries = {}
        @handles = {}
        @mutex = Mutex.new
      end

      # => "localhost:PORT", starting the companion when needed.
      def ensure_running(udid)
        @mutex.synchronize do
          entry = @entries[udid]
          return address(entry) if entry && healthy_entry?(entry)

          stop_entry(udid) if entry
          start(udid)
        end
      end

      def healthy?(udid)
        @mutex.synchronize do
          entry = @entries[udid]
          !entry.nil? && healthy_entry?(entry)
        end
      end

      def running?(udid) = @mutex.synchronize { @entries.key?(udid) }

      def stop(udid) = @mutex.synchronize { stop_entry(udid) }

      def stop_all = @mutex.synchronize { @entries.keys.each { |udid| stop_entry(udid) } }

      private

      def start(udid)
        port = @port_allocator.call
        argv = [ @companion_path, "--udid", udid, "--grpc-port", port.to_s ]
        pid = begin
          @spawner.call(argv)
        rescue Errno::ENOENT, Errno::EACCES => e
          raise ToolMissing.new("#{@companion_path} is not installed or not executable (#{e.class})", tool: @companion_path)
        end
        entry = Entry.new(udid: udid, pid: pid, port: port)
        @entries[udid] = entry
        wait_healthy(entry)
        address(entry)
      end

      def wait_healthy(entry)
        waited = 0.0
        step = 0.25
        until healthy_entry?(entry)
          unless @liveness.call(entry.pid)
            @entries.delete(entry.udid)
            raise CompanionNotRunning.new("idb_companion for #{entry.udid} exited during startup", udid: entry.udid)
          end
          if waited >= @start_timeout
            stop_entry(entry.udid)
            raise CommandTimeout.new("idb_companion for #{entry.udid} did not become healthy within #{@start_timeout}s", udid: entry.udid)
          end
          @sleeper.call(step)
          waited += step
        end
      end

      def healthy_entry?(entry)
        @liveness.call(entry.pid) && @health_check.call("localhost", entry.port)
      end

      def stop_entry(udid)
        entry = @entries.delete(udid)
        @killer.call(entry.pid) if entry
      end

      def address(entry) = "localhost:#{entry.port}"

      def spawn_process(argv)
        handle = Syrus::Host::ProcessRunner.new(
          env: Syrus::Host::ProcessRunner.forwarded_env(%w[PATH HOME USER TMPDIR DEVELOPER_DIR]), command: argv,
          mounts: Syrus::Host::ProcessRunner.probe_mounts, network: "grader", timeout: COMPANION_CEILING,
          kind: "runtime_session", run: Thread.current[:syrus_current_run]
        ).start
        @handles[handle.pid] = handle
        handle.pid
      end

      def kill_process(pid)
        @handles.delete(pid)&.cancel!
      rescue StandardError
        nil
      end

      def process_alive?(pid)
        handle = @handles[pid]
        !handle.nil? && handle.alive?
      end

      def port_open?(host, port)
        Socket.tcp(host, port, connect_timeout: 1) { true }
      rescue SystemCallError, SocketError
        false
      end

      def free_port
        server = TCPServer.new("127.0.0.1", 0)
        server.addr[1]
      ensure
        server&.close
      end
    end
  end
end
