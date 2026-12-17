module ContainerExecution
  class Backend < Syrus::Host::ExecutionBackendBase
    include Syrus::Host::ExecutionBackend

    MCP_SOCKET_CONTAINER_PATH = "/run/syrus/mcp.sock".freeze

    def self.available_for?(request)
      new.available_for?(request)
    end

    def available_for?(request)
      policy = WorkloadPolicy::Base.resolve(request)
      !!(policy&.available? &&
        seed_image_available_for?(request) &&
        Configuration.docker_command_path.present? &&
        Configuration.docker_transport_available? &&
        all_mounts_host_visible?(request))
    end

    CONTAINER_LABEL = "io.syrus.execution=true".freeze
    REMOVE_TIMEOUT_SECONDS = 30

    # `container_name` names each container so it can be removed when the
    # Docker client is killed; see #run_in_image.
    def initialize(container_name: -> { "syrus-exec-#{SecureRandom.hex(8)}" })
      @container_name = container_name
    end

    def run(request)
      validate_request!(request)
      policy = WorkloadPolicy::Base.resolve(request)
      SeedImage.new(request).with_image { |image| run_in_image(request, policy, image) }
    end

    private

    # The process ProcessRunner supervises is the Docker client, not the
    # workload. A normal exit is fine -- `--rm` removes the container -- but a
    # timeout, a stop or an operator kill ends with SIGKILL to the client,
    # which leaves the container running with nothing watching it. Any run
    # that did not end in an exit status therefore removes its container by
    # name. `--init` makes the container's first process forward the client's
    # TERM to the command, so the graceful part of a stop reaches it too.
    def run_in_image(request, policy, image)
      name = @container_name.call
      result = nil
      begin
        result = launch(request, policy, image, name)
      ensure
        remove_container(name) if result.nil? || result.exit_status.nil?
      end
      result
    end

    def remove_container(name)
      Syrus::Host::ProcessRunner.new(
        env: Configuration.docker_client_env,
        command: [ Configuration.docker_command_path, "rm", "--force", name ],
        mounts: Syrus::Host::ProcessRunner.probe_mounts,
        network: "grader",
        timeout: REMOVE_TIMEOUT_SECONDS
      ).capture
    rescue StandardError => e
      Rails.logger.warn("[ContainerExecution] could not remove container #{name}: #{e.class}: #{e.message}")
    end

    def launch(request, policy, image, name)
      Syrus::Host::ProcessRunner.new(
        # The Docker client needs the worker's transport settings; they are
        # not forwarded into the container (see #env_args).
        env: policy.process_env.merge(Configuration.docker_client_env),
        command: docker_command(request, image, name),
        mounts: request.mounts,
        network: "grader",
        # The limits are translated into the container command below. Applying
        # them again to the short-lived Docker client would constrain the
        # transport process instead of the workload.
        resource_limits: nil,
        timeout: request.timeout,
        stdin_data: request.stdin_data,
        unsetenv_others: request.unsetenv_others,
        pgroup: request.pgroup,
        stop_requested: request.stop_requested,
        on_output_chunk: request.on_output_chunk,
        on_output_line: request.on_output_line,
        kill_grace_seconds: request.kill_grace_seconds,
        silent_timeout: request.silent_timeout,
        activity_probe: request.activity_probe,
        kind: request.kind,
        run: request.run,
        workflow: request.workflow,
        job: request.job,
        chat_session: request.chat_session,
        agent: request.agent,
        display_command: request.display_command || request.command.join(" "),
        on_spawned_process: request.on_spawned_process,
        resource_attribution: runtime_image_attribution(request),
        backend: Syrus::Host::LocalExecution.new
      ).run
    end

    # This runner registers the process that actually runs a pinned image, so
    # it carries the digest: registration then checks revocation atomically
    # with launch, and a severe revocation can find the turn to terminate it.
    def runtime_image_attribution(request)
      policy = request.workload_policy
      digest = policy.runtime_image_digest if policy.respond_to?(:runtime_image_digest)
      digest.present? ? { "runtime_image_digest" => digest } : {}
    end

    def docker_command(request, image, name)
      policy = WorkloadPolicy::Base.resolve(request)
      [
        Configuration.docker_command_path,
        "run",
        "--rm",
        "--init",
        "--name", name,
        "--label", CONTAINER_LABEL,
        "--network",
        policy.network,
        *policy.extra_run_args,
        *resource_limit_args(request.resource_limits),
        *mount_args(request),
        *env_args(request),
        "--workdir",
        policy.container_workdir(container_workdir(request)),
        image,
        *request.command
      ].compact
    end

    def mount_args(request)
      policy = WorkloadPolicy::Base.resolve(request)
      args = []
      request.mounts.read_write.each { |mount| args.concat(bind_mount_args(mount, readonly: false, mount_path: policy.mount_path_for(mount))) }
      request.mounts.read_only.each { |mount| args.concat(bind_mount_args(mount, readonly: true, mount_path: policy.mount_path_for(mount))) }
      args.concat(bind_mount_args(request.mounts.artifacts, readonly: false)) if request.mounts.artifacts
      tool_paths(policy).each do |path|
        args.concat([ "--mount", "type=bind,src=#{Configuration.host_path_for(path)},dst=#{path},readonly" ])
      end
      args.concat(mcp_socket_mount_args) if policy.mount_mcp_socket?
      args
    end

    def bind_mount_args(mount, readonly:, mount_path: mount.mount_path)
      options = [
        "type=bind",
        "src=#{Configuration.host_path_for(mount.host_path)}",
        "dst=#{mount_path}"
      ]
      options << "readonly" if readonly
      [ "--mount", options.join(",") ]
    end

    def mcp_socket_mount_args
      socket_path = Configuration.mcp_socket_path
      return [] if socket_path.blank?

      [ "--mount", "type=bind,src=#{Configuration.host_path_for(socket_path)},dst=#{MCP_SOCKET_CONTAINER_PATH},readonly" ]
    end

    def env_args(request)
      policy = WorkloadPolicy::Base.resolve(request)
      injected = policy.injected_env.flat_map { |key, value| [ "--env", "#{key}=#{value}" ] }
      injected_keys = policy.injected_env.keys.map(&:to_s)
      inherited = policy.forwarded_env.keys.reject { |key| key.to_s.in?(injected_keys) }
        .flat_map { |key| [ "--env", key.to_s ] }
      inherited + injected + (policy.mount_mcp_socket? ? mcp_socket_env_args : [])
    end

    def mcp_socket_env_args
      return [] if Configuration.mcp_socket_path.blank?

      [ "--env", "SYRUS_PERSISTENT_MCP_SOCKET=#{MCP_SOCKET_CONTAINER_PATH}" ]
    end

    def resource_limit_args(limits)
      return [] unless limits

      [
        *memory_args(limits),
        *cpu_args(limits),
        *io_args(limits)
      ]
    end

    def memory_args(limits)
      limits.memory_max.present? ? [ "--memory", limits.memory_max.to_s ] : []
    end

    def cpu_args(limits)
      quota, period = limits.cpu_max.to_s.split(/\s+/, 2)
      return [] if quota.blank? || period.blank?

      [ "--cpu-quota", quota, "--cpu-period", period ]
    end

    def io_args(limits)
      limits.io_weight.present? ? [ "--blkio-weight", limits.io_weight.to_s ] : []
    end

    def container_workdir(request)
      matching_mount = request.mounts.declared_mounts.find { |mount| mount.include?(request.chdir) }
      return request.chdir unless matching_mount

      relative = Pathname.new(request.chdir).expand_path
        .relative_path_from(Pathname.new(matching_mount.host_path).expand_path)
        .to_s
      relative == "." ? matching_mount.mount_path : File.join(matching_mount.mount_path, relative)
    end

    def all_mounts_host_visible?(request)
      policy = WorkloadPolicy::Base.resolve(request)
      request.mounts.declared_mounts.all? { |mount| Configuration.host_path_for(mount.host_path).present? } &&
        tool_paths(policy).all? { |path| Configuration.host_path_for(path).present? } &&
        (!policy.mount_mcp_socket? || mcp_socket_host_visible?)
    end

    # Toolchains the worker installs outside the workspace (mise's data
    # directory, for one) that a command's environment still points at. Only
    # policies that opt in receive them, always read-only, at the same path.
    def tool_paths(policy)
      policy.mount_tool_paths? ? Configuration.read_only_tool_paths : []
    end

    def mcp_socket_host_visible?
      socket_path = Configuration.mcp_socket_path
      socket_path.blank? || Configuration.host_path_for(socket_path).present?
    end

    def seed_image_available_for?(request)
      return true if request.workload_policy&.respond_to?(:runtime_image) && request.workload_policy.runtime_image.present?
      return true if Configuration.image.present?
      return false unless Configuration.devcontainer_enabled? && request.job&.repository

      if request.workflow
        return request.workflow.artifact(WorkflowArtifactContributor::ARTIFACT_KEY).present?
      end

      DevcontainerSpec.for_job(request.job).present?
    end
  end
end
