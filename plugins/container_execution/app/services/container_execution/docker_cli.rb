module ContainerExecution
  # Renders a RunSpec as a `docker run` command, for a host where the worker
  # may use a Docker daemon itself. Applies the same hardening the broker
  # enforces, and maps each bind source through
  # SYRUS_CONTAINER_EXECUTION_HOST_PATHS.
  module DockerCli
    LABEL = "io.syrus.execution=true".freeze

    module_function

    def run_command(spec)
      limits = spec.fetch("limits")
      [
        Configuration.docker_command_path, "run", "--rm", "--init",
        *(spec["stdin"].to_s.empty? ? [] : [ "--interactive" ]),
        "--name", spec.fetch("name"),
        "--label", LABEL,
        *spec.fetch("labels").flat_map { |key, value| [ "--label", "#{key}=#{value}" ] },
        "--network", spec.fetch("network"),
        *spec.fetch("dns").flat_map { |server| [ "--dns", server ] },
        *(spec.fetch("read_only_root") ? [ "--read-only" ] : []),
        "--user", spec.fetch("user"),
        "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
        *(spec.fetch("seccomp").empty? ? [] : [ "--security-opt", "seccomp=#{spec.fetch("seccomp")}" ]),
        *limit_args(limits),
        *spec.fetch("tmpfs").flat_map { |tmpfs| [ "--tmpfs", "#{tmpfs.fetch("target")}:#{tmpfs.fetch("options")}" ] },
        *spec.fetch("mounts").flat_map { |mount| mount_args(mount) },
        # Values travel in the client's environment, not its command line,
        # where every process on the host could read them.
        *spec.fetch("env").keys.sort.flat_map { |key| [ "--env", key ] },
        "--workdir", spec.fetch("workdir"),
        spec.fetch("image"),
        *spec.fetch("command")
      ]
    end

    def visible?(path) = Configuration.host_path_for(path).present?

    def limit_args(limits)
      args = []
      args += [ "--pids-limit", limits["pids_limit"].to_s ] if limits["pids_limit"].to_i.positive?
      args += [ "--memory", limits["memory_bytes"].to_s ] if limits["memory_bytes"].to_i.positive?
      args += [ "--cpus", format("%g", limits["nano_cpus"] / 1e9) ] if limits["nano_cpus"].to_i.positive?
      if limits["cpu_quota"].to_i.positive?
        args += [ "--cpu-quota", limits["cpu_quota"].to_s, "--cpu-period", limits["cpu_period"].to_s ]
      end
      args += [ "--blkio-weight", limits["blkio_weight"].to_s ] if limits["blkio_weight"].to_i.positive?
      args
    end

    def mount_args(mount)
      options = [ "type=bind", "src=#{Configuration.host_path_for(mount.fetch("source"))}", "dst=#{mount.fetch("target")}" ]
      options << "readonly" if mount.fetch("read_only")
      [ "--mount", options.join(",") ]
    end
  end
end
