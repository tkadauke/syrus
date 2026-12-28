require "json"
require "open3"
require "rbconfig"
require_relative "target_graph/execution_capabilities"
# config/queue.yml renders this before Rails exists; keep these self-contained.
require_relative "run_process_parallelism"
require_relative "run_host_admission_capacity"
require "timeout"

class WorkerCapabilities
  ENV_KEY = "SYRUS_WORKER_CAPABILITIES".freeze
  PROBE_TIMEOUT_SECONDS = 2
  IOS_SIMULATOR_SAMPLE_LIMIT = 20
  ARCH_QUEUE_ALIASES = {
    "x86_64" => "amd64",
    "x64" => "amd64",
    "amd64" => "amd64",
    "arm64" => "arm64",
    "aarch64" => "arm64"
  }.freeze
  DEFAULT_QUEUE_ARCH_BY_OS = {
    "linux" => "amd64",
    "macos" => "arm64"
  }.freeze

  ToolProbe = Data.define(:dimension, :token, :diagnostic_key, :command, :available_value, :diagnostics, :timeout)
  CommandResult = Data.define(:success, :output, :status)

  TOOL_PROBES = [
    ToolProbe.new(dimension: "toolchain", token: "xcode", diagnostic_key: "xcode", command: [ "xcodebuild", "-version" ], available_value: true, diagnostics: nil, timeout: nil),
    ToolProbe.new(dimension: "feature", token: "swift_driver", diagnostic_key: "swift_driver", command: [ "xcrun", "swiftc", "--version" ], available_value: true, diagnostics: nil, timeout: nil),
    ToolProbe.new(dimension: "feature", token: "swift_frontend", diagnostic_key: "swift_frontend", command: [ "xcrun", "swift-frontend", "--version" ], available_value: true, diagnostics: nil, timeout: nil),
    ToolProbe.new(dimension: "feature", token: "apple_clang", diagnostic_key: "apple_clang", command: [ "xcrun", "clang", "--version" ], available_value: true, diagnostics: nil, timeout: nil),
    ToolProbe.new(dimension: "feature", token: "clang_cache", diagnostic_key: "clang_cache", command: [ "xcrun", "clang-cache", "--version" ], available_value: true, diagnostics: nil, timeout: nil),
    ToolProbe.new(dimension: "feature", token: "toolchain_cas_plugin", diagnostic_key: "toolchain_cas_plugin", command: [ "xcrun", "--find", "libToolchainCASPlugin.dylib" ], available_value: true, diagnostics: nil, timeout: nil),
    ToolProbe.new(dimension: "feature", token: "xcode_compilation_cache", diagnostic_key: "xcode_compilation_cache", command: [ "xcrun", "swiftc", "-help-hidden" ], available_value: true, diagnostics: nil, timeout: nil),
    ToolProbe.new(dimension: "runtime", token: "ios_simulator", diagnostic_key: "ios_simulator", command: [ "xcrun", "simctl", "list", "runtimes", "-j" ], available_value: true, diagnostics: nil, timeout: nil),
    ToolProbe.new(dimension: "feature", token: "docker", diagnostic_key: "docker", command: [ "docker", "version", "--format", "{{.Server.Version}}" ], available_value: true, diagnostics: nil, timeout: nil)
  ].freeze
  # Plugins contribute probes for toolchains core knows nothing about: where a
  # toolchain lives and how it is laid out belongs to the plugin that needs it,
  # never here.
  #
  # Resolved lazily, never at load time: config/queue.yml renders
  # `queue_names_for` through ERB BEFORE Rails and Active Support exist (see
  # spec/config/queue_partitioning_spec.rb), so touching the plugin registry or
  # any Active Support method while building TOOL_PROBES breaks worker startup.
  # Queue naming only needs os/arch, so an early call simply sees no plugin
  # probes, which is correct rather than merely tolerable.
  PLUGIN_PROBE_PROVIDER = :worker_capability_probe

  VERSION_PROBES = {
    "ruby" => [ RbConfig.ruby, "-e", "print RUBY_ENGINE, ' ', RUBY_VERSION" ],
    "bundler" => [ "bundle", "--version" ],
    "node" => [ "node", "--version" ],
    "npm" => [ "npm", "--version" ],
    "pnpm" => [ "pnpm", "--version" ],
    "yarn" => [ "yarn", "--version" ],
    "bun" => [ "bun", "--version" ],
    "go" => [ "go", "version" ],
    "python" => [ "python3", "--version" ],
    "cargo" => [ "cargo", "--version" ],
    "xcode" => [ "xcodebuild", "-version" ],
    "swift_driver" => [ "xcrun", "swiftc", "--version" ],
    "swift_frontend" => [ "xcrun", "swift-frontend", "--version" ],
    "apple_clang" => [ "xcrun", "clang", "--version" ],
    "clang_cache" => [ "xcrun", "clang-cache", "--version" ],
    "toolchain_cas_plugin" => [ "xcrun", "--find", "libToolchainCASPlugin.dylib" ]
  }.freeze
  DIAGNOSTIC_BUILDERS = {
    "xcode" => :xcode_diagnostics,
    "ios_simulator" => :ios_simulator_diagnostics,
    "swift_driver" => :first_line_version_diagnostics,
    "swift_frontend" => :first_line_version_diagnostics,
    "apple_clang" => :first_line_version_diagnostics,
    "clang_cache" => :first_line_version_diagnostics,
    "toolchain_cas_plugin" => :first_line_version_diagnostics,
    "xcode_compilation_cache" => :xcode_compilation_cache_diagnostics
  }.freeze
  CAPABILITY_PREDICATES = {
    "ios_simulator" => :ios_simulator_available?,
    "xcode_compilation_cache" => :xcode_compilation_cache_available?
  }.freeze

  class << self
    def current
      configured = parse(ENV[ENV_KEY])
      detected = detected_defaults
      merged = detected.fetch(:capabilities).merge(configured)
      merged.delete("arch") if present_value?(configured["os"]) && blank_value?(configured["arch"])
      capabilities = TargetGraph::ExecutionCapabilities.new(**symbolize_keys(merged))

      {
        capabilities: capabilities.to_h,
        diagnostics: detected.fetch(:diagnostics).merge(
          "configured" => configured.any?,
          "env_key" => ENV_KEY,
          "worker_pool_name" => presence(ENV["SYRUS_WORKER_POOL_NAME"]),
          "admission_capacity" => RunHostAdmissionCapacity.snapshot
        ).merge(overlayfs_diagnostics).merge(cgroup_delegation_diagnostics).merge(environment_smoke_diagnostics)
      }
    end

    # Whether this worker's toolchain actually works (WorkerEnvironmentSmoke).
    # Published with the capabilities so every place that records them --
    # the instance heartbeat, health samples -- records it too, and
    # RunQueueResolver can keep work off a worker whose required check failed.
    # Guarded like the probes above: a failing smoke run never takes
    # capability reporting down, and only worker processes publish one.
    def environment_smoke_diagnostics
      return {} unless defined?(Rails) && defined?(WorkerEnvironmentSmoke)
      return {} unless WorkerEnvironmentSmoke.publishable?

      { WorkerEnvironmentSmoke::DIAGNOSTIC_KEY => WorkerEnvironmentSmoke.current }
    rescue StandardError => e
      debug_log { "[WorkerCapabilities] environment smoke failed: #{e.class}: #{e.message}" }
      {}
    end

    # Why grader fan-out can or cannot mount overlayfs on this worker. Resolved
    # lazily and guarded: queue config renders `current` before Rails loads, and
    # a failing probe must never take capability reporting down.
    def overlayfs_diagnostics
      return {} unless defined?(Rails) && defined?(ImmutableSourceCheckoutOverlay)

      { "overlayfs" => ImmutableSourceCheckoutOverlay.capability.to_h }
    rescue StandardError => e
      debug_log { "[WorkerCapabilities] overlayfs diagnostics failed: #{e.class}: #{e.message}" }
      {}
    end

    # Whether this worker can host adaptive per-workload resource limits.
    # Guarded like the overlayfs probe: a failing probe never takes capability
    # reporting down.
    def cgroup_delegation_diagnostics
      return {} unless defined?(Rails) && defined?(CgroupDelegationProbe)

      { "cgroup_delegation" => CgroupDelegationProbe.capability }
    rescue StandardError => e
      debug_log { "[WorkerCapabilities] cgroup delegation diagnostics failed: #{e.class}: #{e.message}" }
      {}
    end

    # Detection is memoized for the process; tests that stub probes need a way
    # to clear it.
    def reset_detection_cache!
      @detected_defaults = nil
      @tool_versions = nil
    end

    def parse(raw)
      return {} if blank_value?(raw)

      pairs = raw.to_s.split(/[,\s]+/).filter_map do |entry|
        key, value = entry.split(":", 2)
        key = normalize_key(key)
        value = value.to_s.strip
        next if blank_value?(key) || blank_value?(value)

        [ key, value ]
      end

      normalize(pairs.each_with_object({}) { |(key, value), hash| (hash[key] ||= []) << value })
    end

    def normalize(raw)
      return {} if blank_value?(raw)
      return normalize_string(raw) if raw.is_a?(String)
      return raw.to_h if raw.is_a?(TargetGraph::ExecutionCapabilities)

      unless raw.is_a?(Hash)
        raise ArgumentError, "worker capabilities must be a Hash, String, or TargetGraph::ExecutionCapabilities"
      end

      normalized = raw.to_h.each_with_object({}) do |(key, value), hash|
        dimension = normalize_key(key)
        next unless TargetGraph::ExecutionCapabilities::DIMENSIONS.include?(dimension)

        hash[dimension] = value
      end

      TargetGraph::ExecutionCapabilities.new(**symbolize_keys(normalized)).to_h
    rescue ArgumentError => e
      raise e unless raw.is_a?(Hash)

      TargetGraph::ExecutionCapabilities.new(
        os: supported_values(raw, "os", TargetGraph::ExecutionCapabilities::ALLOWED_OS_VALUES),
        arch: supported_values(raw, "arch"),
        toolchain: supported_values(raw, "toolchain"),
        runtime: supported_values(raw, "runtime")
      ).to_h
    end

    def queue_names_for(base_queue, capabilities: current.fetch(:capabilities))
      capabilities = normalize(capabilities)
      os = Array(capabilities["os"]).first.to_s
      requested_arch = Array(capabilities["arch"]).first
      arch = present_value?(requested_arch) ? requested_arch : DEFAULT_QUEUE_ARCH_BY_OS[os]
      queue_arch = ARCH_QUEUE_ALIASES.fetch(arch, queue_token(arch))

      queues = []
      if base_queue.to_s == "runs" && Array(capabilities["toolchain"]).include?("gh_broker")
        queues << "runs_gh_broker"
      end
      queues << base_queue.to_s if blank_value?(os) || os == "linux"
      queues << [ base_queue, queue_token(os), queue_arch ].join("-") if present_value?(os) && present_value?(queue_arch)
      queues.uniq
    end

    def environment_fingerprint_metadata
      detected = current
      {
        "capabilities" => detected.fetch(:capabilities),
        "runtime" => {
          "ruby_engine" => RUBY_ENGINE,
          "ruby_version" => RUBY_VERSION,
          "ruby_platform" => RUBY_PLATFORM,
          "host_os" => RbConfig::CONFIG.fetch("host_os", nil).to_s,
          "host_cpu" => RbConfig::CONFIG.fetch("host_cpu", nil).to_s
        },
        "tool_versions" => tool_versions
      }
    end

    private

    # A JSON column can hand back a JSON-encoded string (double-encoded
    # write) or a "key:value" env-style string instead of a Hash.
    def normalize_string(raw)
      parsed = begin
        JSON.parse(raw)
      rescue JSON::ParserError
        nil
      end
      return normalize(parsed) if parsed.is_a?(Hash)

      parse(raw)
    end

    # Memoized for the life of the process. Probing spawns a subprocess per
    # TOOL_PROBE, and this runs on every heartbeat
    # (InstanceVersionSupervisor, WorkerHostHealthSampler), so re-detecting
    # each time pays for several processes to learn an answer that cannot
    # change: a worker does not gain a toolchain without being restarted. A
    # worker whose toolchain is changed underneath it reports the old answer
    # until it restarts, which is the same contract the os token already had.
    def detected_defaults
      @detected_defaults ||= detect_defaults
    end

    def detect_defaults
      os = os_token
      capabilities = {}
      capabilities["os"] = [ os ] if TargetGraph::ExecutionCapabilities::ALLOWED_OS_VALUES.include?(os)
      capabilities["arch"] = [ arch_token ] if present_value?(arch_token)
      diagnostics = {
        "os" => os,
        "arch" => arch_token,
        "host" => host_diagnostics(os)
      }

      (TOOL_PROBES + plugin_tool_probes).each do |probe|
        result = command_result(probe.command, timeout: probe.timeout || PROBE_TIMEOUT_SECONDS)
        probe_diagnostics = probe_diagnostics(probe, result)
        diagnostics[probe.diagnostic_key] = result.success
        diagnostics["#{probe.diagnostic_key}_probe_status"] = result.status
        diagnostics.merge!(probe.diagnostics || {}).merge!(probe_diagnostics)
        next unless capability_available?(probe, result, probe_diagnostics) && TargetGraph::ExecutionCapabilities::DIMENSIONS.include?(probe.dimension)

        capabilities[probe.dimension] = Array(capabilities[probe.dimension]) | [ probe.token ]
      end

      { capabilities: capabilities, diagnostics: diagnostics }
    end

    # Guarded on every side: the registry may not be defined yet (early ERB),
    # a provider may not answer, and a provider that raises must not take worker
    # capability detection down with it -- a worker that advertises slightly
    # less is recoverable, a worker that will not boot is not.
    def plugin_tool_probes
      return [] unless defined?(Syrus::PluginRegistry)

      Array(Syrus::PluginRegistry.providers_for(PLUGIN_PROBE_PROVIDER)).flat_map do |provider|
        next [] unless provider.respond_to?(:capability_probes)

        Array(provider.capability_probes).filter_map { |probe| build_plugin_probe(probe) }
      end
    rescue StandardError => e
      debug_log { "[WorkerCapabilities] plugin probe discovery failed: #{e.class}: #{e.message}" }
      []
    end

    def build_plugin_probe(probe)
      return probe if probe.is_a?(ToolProbe)
      return nil unless probe.respond_to?(:to_h)

      attrs = probe.to_h.transform_keys(&:to_sym)
      dimension = attrs[:dimension].to_s
      command = Array(attrs[:command]).map(&:to_s)
      return nil unless TargetGraph::ExecutionCapabilities::DIMENSIONS.include?(dimension)
      return nil if command.empty? || attrs[:token].to_s.empty?

      ToolProbe.new(
        dimension: dimension,
        token: attrs[:token].to_s,
        diagnostic_key: (attrs[:diagnostic_key] || attrs[:token]).to_s,
        command: command,
        available_value: attrs.fetch(:available_value, true),
        diagnostics: attrs[:diagnostics]&.to_h&.transform_keys(&:to_s),
        timeout: attrs[:timeout]&.to_f
      )
    end

    def normalize_key(raw)
      key = raw.to_s.strip.downcase
      {
        "toolchains" => "toolchain",
        "runtimes" => "runtime"
      }.fetch(key, key)
    end

    def supported_values(raw, dimension, allowlist = nil)
      value = raw.to_h[dimension] || raw.to_h[dimension.to_sym]
      values = Array(value).map { |entry| entry.to_s.strip.downcase }.reject { |entry| blank_value?(entry) }
      values &= allowlist if allowlist
      values
    end

    def queue_token(value)
      value.to_s.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-|-+\z/, "")
    end

    def symbolize_keys(hash)
      hash.transform_keys { |key| key.to_s.to_sym }
    end

    def os_token
      host_os = RbConfig::CONFIG.fetch("host_os", RUBY_PLATFORM).downcase
      return "macos" if host_os.include?("darwin")
      return "linux" if host_os.include?("linux")
      token = host_os.gsub(/[^a-z0-9_.+-]+/, "_")
      present_value?(token) ? token : "unknown"
    end

    def arch_token
      host_cpu = RbConfig::CONFIG.fetch("host_cpu", RUBY_PLATFORM).downcase
      return "arm64" if host_cpu.match?(/arm64|aarch64/)
      return "x86_64" if host_cpu.match?(/x86_64|amd64/)

      token = host_cpu.gsub(/[^a-z0-9_.+-]+/, "_")
      present_value?(token) ? token : "unknown"
    end

    def command_available?(command)
      command_result(command).success
    end

    def command_result(command, timeout: PROBE_TIMEOUT_SECONDS)
      capture = capability_probe(command, timeout: timeout)
      CommandResult.new(
        success: capture.success?,
        output: "#{capture.stdout}#{capture.stderr}",
        status: probe_status(capture)
      )
    rescue Errno::ENOENT
      CommandResult.new(success: false, output: "", status: "not_found")
    rescue Errno::EACCES
      CommandResult.new(success: false, output: "", status: "not_executable")
    rescue Timeout::Error
      debug_log { "[WorkerCapabilities] probe timed out #{command.first}" }
      CommandResult.new(success: false, output: "", status: "timed_out")
    rescue StandardError => e
      debug_log { "[WorkerCapabilities] probe failed #{command.first}: #{e.class}: #{e.message}" }
      CommandResult.new(success: false, output: "", status: "error")
    end

    def probe_status(capture)
      return "available" if capture.success?
      return "timed_out" if capture.result.timed_out?
      return "not_executable" if capture.result.exit_status == 126
      return "not_found" if capture.result.exit_status == 127

      "failed"
    end

    def probe_diagnostics(probe, result)
      return {} unless result.success

      builder = DIAGNOSTIC_BUILDERS[probe.diagnostic_key]
      builder ? send(builder, result.output, probe.diagnostic_key) : {}
    end

    def capability_available?(probe, result, diagnostics)
      return false unless result.success

      predicate = CAPABILITY_PREDICATES[probe.diagnostic_key]
      predicate ? send(predicate, diagnostics) : true
    end

    def ios_simulator_available?(diagnostics)
      diagnostics["ios_simulator_runtime_count"].to_i.positive?
    end

    def xcode_compilation_cache_available?(diagnostics)
      diagnostics["xcode_compilation_cache_setting_available"] == true
    end

    def first_line_version_diagnostics(output, diagnostic_key)
      { "#{diagnostic_key}_version" => presence(output.to_s.lines.first.to_s.strip) }.compact
    end

    def xcode_compilation_cache_diagnostics(output, _diagnostic_key = nil)
      {
        "xcode_compilation_cache_setting_available" => output.to_s.include?("-cache-compile-job"),
        "xcode_compilation_cache_diagnostic_remarks_available" => output.to_s.match?(/cache.*remark/i)
      }
    end

    def host_diagnostics(os)
      diagnostics = {
        "ruby_platform" => RUBY_PLATFORM,
        "host_os" => RbConfig::CONFIG.fetch("host_os", nil).to_s,
        "host_cpu" => RbConfig::CONFIG.fetch("host_cpu", nil).to_s
      }
      diagnostics["macos_version"] = macos_version if os == "macos"
      diagnostics.compact
    end

    def macos_version
      result = command_result([ "sw_vers", "-productVersion" ])
      return nil unless result.success

      presence(result.output.lines.first.to_s.strip)
    end

    def xcode_diagnostics(version_output, _diagnostic_key = nil)
      diagnostics = {
        "xcode_version" => parse_xcode_version(version_output),
        "xcode_build_version" => parse_xcode_build_version(version_output)
      }

      developer_dir = command_result([ "xcode-select", "-p" ])
      if developer_dir.success
        selected_developer_dir = presence(developer_dir.output.lines.first.to_s.strip)
        diagnostics["developer_dir"] = selected_developer_dir
        diagnostics["xcode_path"] = xcode_path_from_developer_dir(selected_developer_dir)
      end

      command_line_tools = command_result([ "xcrun", "--find", "xcodebuild" ])
      diagnostics["command_line_tools_usable"] = command_line_tools.success
      diagnostics["xcodebuild_path"] = presence(command_line_tools.output.lines.first.to_s.strip) if command_line_tools.success
      diagnostics.compact
    end

    def ios_simulator_diagnostics(runtimes_output, _diagnostic_key = nil)
      runtimes = parse_available_ios_runtimes(runtimes_output)
      diagnostics = {
        "ios_simulator_runtimes" => runtimes,
        "ios_simulator_runtime_count" => runtimes.size
      }

      devices = ios_simulator_devices
      diagnostics["ios_simulator_devices"] = devices if devices.any?
      diagnostics["ios_simulator_device_count"] = devices.size
      diagnostics
    end

    # `[1]` rather than ActiveSupport's `second`: queue config ERB is rendered
    # before Rails and Active Support load (see the queue partitioning spec),
    # and this probe runs in that path on any machine with xcodebuild present.
    def parse_xcode_version(output)
      output.to_s.lines.find { |line| line.start_with?("Xcode ") }&.split&.[](1)
    end

    def parse_xcode_build_version(output)
      output.to_s.lines.find { |line| line.start_with?("Build version ") }&.sub("Build version ", "")&.strip
    end

    def xcode_path_from_developer_dir(developer_dir)
      return nil if blank_value?(developer_dir)

      developer_dir.to_s.sub(%r{/Contents/Developer\z}, "")
    end

    def parse_available_ios_runtimes(output)
      payload = JSON.parse(output)
      Array(payload["runtimes"]).filter_map do |runtime|
        next unless runtime["isAvailable"]
        next unless runtime["platform"] == "iOS" || runtime["identifier"].to_s.include?("iOS")

        {
          "name" => runtime["name"],
          "version" => runtime["version"],
          "identifier" => runtime["identifier"]
        }.compact
      end
    rescue JSON::ParserError
      []
    end

    def ios_simulator_devices
      result = command_result([ "xcrun", "simctl", "list", "devices", "-j" ])
      return [] unless result.success

      payload = JSON.parse(result.output)
      Array(payload["devices"]).flat_map do |runtime, devices|
        next [] unless runtime.to_s.include?("iOS")

        Array(devices).filter_map do |device|
          next unless device["isAvailable"]

          {
            "name" => device["name"],
            "udid" => device["udid"],
            "state" => device["state"],
            "runtime" => runtime
          }.compact
        end
      end.first(IOS_SIMULATOR_SAMPLE_LIMIT)
    rescue JSON::ParserError
      []
    end

    # Like capability detection, version probing describes the worker image,
    # which cannot change underneath a running worker. Immutable checkout
    # fingerprints call this repeatedly, so keep the subprocess results for
    # the process lifetime.
    def tool_versions
      @tool_versions ||= detect_tool_versions
    end

    def detect_tool_versions
      VERSION_PROBES.filter_map do |name, command|
        capture = capability_probe(command)
        next unless capture.success?

        version = "#{capture.stdout}#{capture.stderr}".lines.first.to_s.strip
        next if blank_value?(version)

        [ name, version ]
      rescue Errno::ENOENT, Timeout::Error
        nil
      rescue StandardError => e
        debug_log { "[WorkerCapabilities] version probe failed #{command.first}: #{e.class}: #{e.message}" }
        nil
      end.to_h
    end

    def blank_value?(value)
      value.nil? || (value.respond_to?(:empty?) && value.empty?)
    end

    def present_value?(value)
      !blank_value?(value)
    end

    def presence(value)
      present_value?(value) ? value : nil
    end

    def capability_probe(command, timeout: PROBE_TIMEOUT_SECONDS)
      capture = ProcessRunner.new(
        # Keep the probe environment scrubbed while exposing tools installed by
        # the worker image in directories outside the sandbox's default PATH.
        env: { "PATH" => ENV.fetch("PATH", "") }, command: command, mounts: ProcessRunner.probe_mounts,
        network: "grader", timeout: timeout, kind: "runtime_probe"
      ).capture
      debug_log { "[WorkerCapabilities] probe timed out #{command.first}" } if capture.result.timed_out?
      capture
    end

    def debug_log(&block)
      return unless defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger

      Rails.logger.debug(&block)
    end
  end
end
