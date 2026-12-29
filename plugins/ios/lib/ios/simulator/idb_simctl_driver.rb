require "tmpdir"
require "securerandom"
require_relative "driver"
require_relative "command_runner"
require_relative "companion_manager"
require_relative "mjpeg_splitter"
require_relative "parsers"

module Ios
  module Simulator
    # Driver backed by Apple's `simctl` (device lifecycle, install, launch,
    # terminate, logs) and Facebook's idb (HID input, accessibility tree,
    # screenshots, video). Works with any app: nothing is injected into, or
    # required of, the app under test.
    #
    # A device's `idb_companion` is started on first use of an idb operation and
    # reused until `shutdown`; see CompanionManager.
    #
    # Verification status: exercised only against recorded fixtures and fake
    # executables. The exact idb flags below follow idb's documented CLI but have
    # never run against a real simulator.
    class IdbSimctlDriver < Driver
      SCREENSHOT_LIMIT = 32 * 1024 * 1024
      DEFAULT_LOG_BYTES = 2 * 1024 * 1024
      CODECS = { mjpeg: "mjpeg", h264: "h264" }.freeze

      NOT_BOOTED = /Invalid device state|current state: Shutdown|state: Shutdown|not booted|Unable to .*Shutdown/i
      NO_COMPANION = /failed to connect|no companion|connection refused|UNAVAILABLE|Failed to (?:dial|connect)/i

      attr_reader :companions

      def initialize(runner: CommandRunner.new, companions: nil, xcrun_path: "xcrun", idb_path: "idb",
                     idb_companion_path: "idb_companion", command_timeout: 30, install_timeout: 300, clock: -> { Time.now })
        @runner = runner
        @xcrun = xcrun_path
        @idb = idb_path
        @companions = companions || CompanionManager.new(companion_path: idb_companion_path)
        @command_timeout = command_timeout
        @install_timeout = install_timeout
        @clock = clock
      end

      def list_devices
        Parsers.simctl_devices(simctl("list", "-j", "devices").stdout)
      end

      # Use only the hardware and runtime identifiers. Cloning the template
      # would also copy installed apps, credentials and user data.
      def create_device(template, name:)
        groups = Parsers.parse_json(simctl("list", "-j", "devices").stdout, "simctl list").fetch("devices")
        groups.each do |runtime, entries|
          entry = entries.find { |item| item["udid"] == template.udid }
          next unless entry && entry["deviceTypeIdentifier"].present?

          id = simctl("create", name, entry["deviceTypeIdentifier"], runtime).stdout.strip
          raise InvalidOutput, "simctl create returned an invalid device ID" unless id.match?(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i)

          return template.with(udid: id, name: name, state: "Shutdown")
        end
        raise DeviceNotFound, "cannot determine simulator type for an isolated review"
      end

      def delete_device(udid)
        shutdown(udid)
        simctl("delete", udid)
      end

      def boot(udid)
        result = @runner.call([ @xcrun, "simctl", "boot", udid ], timeout: @command_timeout)
        # Booting a booted device is not an error for a caller who wants it up.
        return true if result.success? || result.stderr.to_s.include?("current state: Booted")

        raise failure(result, "simctl boot")
      end

      # `bootstatus -b` blocks until the device finished booting (and boots it
      # if needed).
      def wait_booted(udid, timeout: 120)
        simctl("bootstatus", udid, "-b", timeout: timeout)
        true
      end

      def shutdown(udid)
        @companions.stop(udid)
        result = @runner.call([ @xcrun, "simctl", "shutdown", udid ], timeout: @command_timeout)
        return true if result.success? || result.stderr.to_s.include?("current state: Shutdown")

        raise failure(result, "simctl shutdown")
      end

      def install(udid, app_path)
        simctl("install", udid, app_path, timeout: @install_timeout)
        true
      end

      # => pid (Integer) or nil when simctl's output has no pid.
      # `env` reaches the launched app: simctl forwards SIMCTL_CHILD_-prefixed
      # variables of its own environment to the app.
      def launch(udid, bundle_id, args: [], env: {})
        child_env = env.to_h.to_h { |key, value| [ "SIMCTL_CHILD_#{key}", value.to_s ] }
        Parsers.launch_pid(simctl("launch", udid, bundle_id, *Array(args).map(&:to_s), env: child_env).stdout)
      end

      def terminate(udid, bundle_id)
        simctl("terminate", udid, bundle_id)
        true
      end

      def screenshot(udid)
        path = File.join(Dir.tmpdir, "ios-sim-#{SecureRandom.hex(8)}.png")
        begin
          idb(udid, "screenshot", path, max_output: 1024 * 1024)
          size = File.size?(path)
          raise InvalidOutput.new("idb screenshot produced no image", udid: udid) unless size
          raise OutputTooLarge.new("screenshot exceeds #{SCREENSHOT_LIMIT} bytes", limit: SCREENSHOT_LIMIT) if size > SCREENSHOT_LIMIT

          File.binread(path)
        ensure
          File.delete(path) if File.exist?(path)
        end
      end

      def describe_ui(udid)
        Parsers.idb_ui_elements(idb(udid, "ui", "describe-all").stdout)
      end

      def tap(udid, x, y)
        idb(udid, "ui", "tap", number(x), number(y))
        true
      end

      def swipe(udid, from_x, from_y, to_x, to_y, duration: 0.3)
        idb(udid, "ui", "swipe", number(from_x), number(from_y), number(to_x), number(to_y), "--duration", number(duration))
        true
      end

      def type_text(udid, text)
        idb(udid, "ui", "text", text.to_s, double_dash: true)
        true
      end

      def press_button(udid, button)
        name = button.to_s.upcase
        raise ArgumentError, "unknown button #{button.inspect}; expected one of #{HARDWARE_BUTTONS.join(', ')}" unless HARDWARE_BUTTONS.include?(name)

        idb(udid, "ui", "button", name)
        true
      end

      def press_key(udid, key_code)
        code = Integer(key_code)
        raise ArgumentError, "key code #{code} out of range" unless code.between?(0, 255)

        idb(udid, "ui", "key", code.to_s)
        true
      end

      def video_stream(udid, codec: :mjpeg, fps: 15, scale: nil, quality: nil, &block)
        format = CODECS[codec.to_s.to_sym] or raise ArgumentError, "unsupported codec #{codec.inspect}; expected #{CODECS.keys.join(', ')}"
        return enum_for(:video_stream, udid, codec: codec, fps: fps, scale: scale, quality: quality) unless block

        options = []
        options.push("--scale-factor", number(scale)) if scale
        options.push("--compression-quality", number(quality)) if quality
        argv = idb_argv(udid, "video-stream", "--fps", fps.to_i.to_s, "--format", format, *options)
        splitter = format == "mjpeg" ? MjpegSplitter.new : nil
        sequence = 0
        emit = lambda do |data|
          block.call(Driver::Frame.new(codec: codec.to_sym, data: data, sequence: sequence += 1, at: @clock.call))
        end
        translate(udid, "idb video-stream") do
          @runner.stream(argv, idle_timeout: @command_timeout) do |chunk|
            splitter ? splitter.push(chunk).each(&emit) : emit.call(chunk.b)
          end
        end
        nil
      end

      # `log show` against the device. Output is bounded; `truncated` says it was cut.
      def logs(udid, since: nil, limit_bytes: nil)
        argv = [ @xcrun, "simctl", "spawn", udid, "log", "show", "--style", "compact" ]
        argv.push("--start", since.respond_to?(:strftime) ? since.strftime("%Y-%m-%d %H:%M:%S") : since.to_s) if since
        result = @runner.call(argv, timeout: @command_timeout * 4, max_output: limit_bytes || DEFAULT_LOG_BYTES, overflow: :truncate)
        raise failure(result, "simctl spawn log show") unless result.success? || result.truncated

        { lines: result.stdout.dup.force_encoding("UTF-8").scrub.lines.map(&:chomp), truncated: result.truncated }
      end

      private

      def simctl(*args, timeout: @command_timeout, env: {})
        result = @runner.call([ @xcrun, "simctl", *args ], timeout: timeout, **(env.empty? ? {} : { env: env }))
        raise failure(result, "simctl #{args.first}") unless result.success?

        result
      end

      def idb(udid, *args, max_output: CommandRunner::DEFAULT_MAX_OUTPUT, double_dash: false)
        translate(udid, "idb #{args.first(2).join(' ')}") do
          argv = idb_argv(udid, *args, double_dash: double_dash)
          result = @runner.call(argv, timeout: @command_timeout, max_output: max_output)
          raise failure(result, "idb #{args.first}", udid: udid) unless result.success?

          result
        end
      end

      # Options go before the positional text so a text starting with "-" is
      # not read as a flag.
      def idb_argv(udid, *args, double_dash: false)
        address = @companions.ensure_running(udid)
        positional = double_dash ? [ args.pop ] : []
        [ @idb, *args, "--udid", udid, "--companion", address, *(double_dash ? [ "--" ] : []), *positional ]
      end

      # A companion cannot start on a shut-down device; say that instead of a
      # generic companion failure.
      def translate(udid, _what)
        yield
      rescue CompanionNotRunning => e
        raise DeviceNotBooted.new("device #{udid} is not booted", udid: udid) unless booted?(udid)

        raise e
      rescue CommandFailed => e
        stderr = e.details[:stderr].to_s
        raise DeviceNotBooted.new("device #{udid} is not booted", udid: udid) if stderr.match?(NOT_BOOTED)
        raise CompanionNotRunning.new("idb_companion is not reachable for #{udid}", udid: udid, stderr: stderr) if stderr.match?(NO_COMPANION)

        raise
      end

      def booted?(udid)
        list_devices.any? { |device| device.udid == udid && device.booted? }
      rescue Error
        true
      end

      def failure(result, what, udid: nil)
        stderr = result.stderr.to_s.dup.force_encoding("UTF-8").scrub.strip
        return DeviceNotBooted.new("#{what}: device is not booted", udid: udid, stderr: stderr[0, 500]) if stderr.match?(NOT_BOOTED)
        return CompanionNotRunning.new("#{what}: idb_companion is not reachable", udid: udid, stderr: stderr[0, 500]) if stderr.match?(NO_COMPANION)

        CommandFailed.new("#{what} failed (exit #{result.exit_status}): #{stderr[0, 300]}", exit_status: result.exit_status, stderr: stderr[0, 2000], udid: udid)
      end

      def number(value) = Float(value).then { |f| f == f.to_i ? f.to_i.to_s : f.to_s }
    end
  end
end
