require "rbconfig"
require "open3"
require "timeout"

module Ios
  # Reports whether this worker has the idb client, via the generic
  # `worker_capability_probe` extension point (core knows nothing about idb).
  #
  # core only models the os/arch/toolchain/runtime dimensions, so the tools are
  # advertised as `toolchain: idb` and `toolchain: idb_companion`; the detected
  # version is published as a diagnostic (`idb_version`).
  # Duck-typed provider: core only calls `.capability_probes(env:)`. (The
  # Syrus::Host mixin is not loadable while a plugin entry file is required.)
  class IdbCapabilityProbe
    TOKEN = "idb".freeze
    EXECUTABLE = "idb".freeze
    VERSION_ARGS = [ "--version" ].freeze
    VERSION_TIMEOUT = 2
    # Where Homebrew and pipx put these when the worker's PATH lacks them.
    EXTRA_DIRS = %w[/opt/homebrew/bin /usr/local/bin].freeze

    class << self
      def capability_probes(env: ENV, runner: nil)
        path = executable_path(env)
        version = path && detect_version(path, runner)
        [ {
          dimension: "toolchain",
          token: self::TOKEN,
          diagnostic_key: self::TOKEN,
          # A missing tool still gets a command that fails with 127 so the
          # diagnostic records "not_found" rather than the probe disappearing.
          command: path ? [ path, *self::VERSION_ARGS ] : [ RbConfig.ruby, "-e", "exit 127" ],
          diagnostics: { "#{self::TOKEN}_version" => version }.compact
        } ]
      end

      def executable_path(env = ENV)
        dirs = env.fetch("PATH", "").split(File::PATH_SEPARATOR) + EXTRA_DIRS
        home = env["HOME"].to_s
        dirs << File.join(home, ".local", "bin") unless home.empty?
        dirs.uniq.map { |dir| File.join(dir, self::EXECUTABLE) }.find { |candidate| File.file?(candidate) && File.executable?(candidate) }
      end

      # First non-empty line of the tool's version output, cut to a sane length.
      def parse_version(output)
        line = output.to_s.lines.map(&:strip).find { |l| !l.empty? }
        line&.then { |value| value[/\d+(?:\.\d+)+\S*/] || value }&.slice(0, 80)
      end

      private

      def detect_version(path, runner)
        output = if runner
          runner.call([ path, *self::VERSION_ARGS ])
        else
          capture = Syrus::Host::ProcessRunner.new(
            env: Syrus::Host::ProcessRunner.forwarded_env(%w[PATH HOME]), command: [ path, *self::VERSION_ARGS ],
            mounts: Syrus::Host::ProcessRunner.probe_mounts, network: "grader", timeout: VERSION_TIMEOUT,
            kind: "runtime_probe", run: Thread.current[:syrus_current_run]
          ).capture(limit: 64 * 1024)
          capture.stdout.to_s + capture.stderr.to_s
        end
        parse_version(output)
      rescue StandardError
        nil
      end
    end
  end

  class IdbCompanionCapabilityProbe < IdbCapabilityProbe
    TOKEN = "idb_companion".freeze
    EXECUTABLE = "idb_companion".freeze
    VERSION_ARGS = [ "--version" ].freeze
  end
end
