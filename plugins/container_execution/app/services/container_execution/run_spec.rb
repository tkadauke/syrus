require "securerandom"

module ContainerExecution
  # One command to run in a container, described once and launched either by
  # the execution broker or, on a host where the worker may use Docker itself,
  # by the Docker CLI. Paths are as the worker sees them; whichever launcher
  # runs it maps them for the daemon.
  #
  # The hash is the broker's wire format (plugins/container_execution/
  # container/internal/spec), so its keys are fixed.
  class RunSpec
    LABEL_PREFIX = "io.syrus.".freeze
    SIZE_UNITS = { "" => 1, "b" => 1, "k" => 1024, "m" => 1024**2, "g" => 1024**3 }.freeze

    def self.container_name = "syrus-exec-#{SecureRandom.hex(8)}"

    def self.build(request, policy, image, name: container_name)
      new(request, policy, image, name).to_h
    end

    def initialize(request, policy, image, name)
      @request = request
      @policy = policy
      @image = image
      @name = name
    end

    def to_h
      options = @policy.run_options
      {
        "name" => @name,
        "image" => @image,
        "command" => @request.command.map(&:to_s),
        "workdir" => @policy.container_workdir(default_workdir),
        "env" => env,
        "user" => options.fetch(:user).to_s,
        "mounts" => mounts,
        "tmpfs" => options.fetch(:tmpfs, []).map { |target, opts| { "target" => target, "options" => opts } },
        "network" => @policy.network.to_s,
        "dns" => Array(options[:dns]).compact.map(&:to_s),
        "labels" => options.fetch(:labels, {}).transform_keys(&:to_s).transform_values(&:to_s),
        "read_only_root" => !!options[:read_only_root],
        "seccomp" => options[:seccomp].to_s,
        "limits" => limits(options),
        "stdin" => @request.stdin_data.to_s
      }
    end

    # Docker's own size syntax ("4g", "256m", "268435456").
    def self.bytes(value)
      match = value.to_s.strip.downcase.match(/\A(\d+)([bkmg]?)\z/)
      match && Integer(match[1]) * SIZE_UNITS.fetch(match[2])
    end

    private

    def env
      forwarded = @policy.forwarded_env.to_h.transform_keys(&:to_s).transform_values(&:to_s)
      injected = @policy.injected_env.to_h.transform_keys(&:to_s).transform_values(&:to_s)
      mcp = @policy.mount_mcp_socket? && Configuration.mcp_socket_path.present? ?
        { "SYRUS_PERSISTENT_MCP_SOCKET" => Backend::MCP_SOCKET_CONTAINER_PATH } : {}
      forwarded.merge(injected).merge(mcp)
    end

    def mounts
      mounts = @request.mounts.read_write.map { |mount| bind(mount.host_path, @policy.mount_path_for(mount), false) }
      mounts += @request.mounts.read_only.map { |mount| bind(mount.host_path, @policy.mount_path_for(mount), true) }
      artifacts = @request.mounts.artifacts
      mounts << bind(artifacts.host_path, artifacts.mount_path, false) if artifacts
      @policy.tool_paths.each { |path| mounts << bind(path, path, true) }
      if @policy.mount_mcp_socket? && Configuration.mcp_socket_path.present?
        mounts << bind(Configuration.mcp_socket_path, Backend::MCP_SOCKET_CONTAINER_PATH, true)
      end
      mounts
    end

    def bind(source, target, read_only)
      { "source" => Pathname.new(source.to_s).expand_path.to_s, "target" => target.to_s, "read_only" => read_only }
    end

    # The request's own limits win over a policy's defaults, as they did when
    # both became Docker flags and the later flag won.
    def limits(options)
      requested = @request.resource_limits
      memory = requested&.memory_max.presence || options[:memory]
      quota, period = requested&.cpu_max.to_s.split(/\s+/, 2)
      cpus = options[:cpus].presence && (Float(options[:cpus]) * 1_000_000_000).to_i
      {
        "memory_bytes" => self.class.bytes(memory) || 0,
        "nano_cpus" => quota.present? && period.present? ? 0 : cpus.to_i,
        "cpu_quota" => quota.to_i,
        "cpu_period" => quota.present? ? period.to_i : 0,
        "blkio_weight" => requested&.io_weight.to_i,
        "pids_limit" => options[:pids_limit].to_i
      }
    end

    def default_workdir
      matching_mount = @request.mounts.declared_mounts.find { |mount| mount.include?(@request.chdir) }
      return @request.chdir unless matching_mount

      relative = Pathname.new(@request.chdir).expand_path
        .relative_path_from(Pathname.new(matching_mount.host_path).expand_path).to_s
      relative == "." ? matching_mount.mount_path : File.join(matching_mount.mount_path, relative)
    end
  end
end
