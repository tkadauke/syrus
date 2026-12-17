module ContainerExecution
  class Backend < Syrus::Host::ExecutionBackendBase
    include Syrus::Host::ExecutionBackend

    MCP_SOCKET_CONTAINER_PATH = "/run/syrus/mcp.sock".freeze
    REMOVE_TIMEOUT_SECONDS = 30

    def self.available_for?(request)
      new.available_for?(request)
    end

    # `container_name` names each container, so a run the worker loses track
    # of can still be found and removed.
    def initialize(container_name: -> { RunSpec.container_name })
      @container_name = container_name
    end

    def available_for?(request)
      policy = WorkloadPolicy::Base.resolve(request)
      return false unless policy&.available? && seed_image_available_for?(request)

      Configuration.broker? ? broker_available?(request, policy) : docker_available?(request, policy)
    end

    def run(request)
      validate_request!(request)
      policy = WorkloadPolicy::Base.resolve(request)
      SeedImage.new(request).with_image do |image|
        spec = RunSpec.build(request, policy, image, name: @container_name.call)
        Configuration.broker? ? run_through_broker(request, spec) : run_with_docker(request, policy, spec)
      end
    end

    private

    # The broker owns the container: when this client exits for any reason,
    # including SIGKILL, the broker sees the connection close and removes it.
    def run_through_broker(request, spec)
      supervised_runner(request,
        env: Broker.client_env,
        command: Broker.client_command,
        stdin_data: JSON.generate(spec),
        # The client talks to the broker, which may be another host on the
        # cluster network; the command itself runs on the network its spec
        # names.
        network: "prepare").run
    end

    # The process supervised here is the Docker client, not the workload. A
    # normal exit is fine -- `--rm` removes the container -- but a timeout, a
    # stop or an operator kill ends with SIGKILL to the client, which would
    # leave the container running with nothing watching it. Any run that did
    # not end in an exit status therefore removes its container by name.
    # `--init` makes the container's first process forward the client's TERM
    # to the command, so the graceful part of a stop reaches it too.
    def run_with_docker(request, policy, spec)
      result = nil
      begin
        result = supervised_runner(request,
          # Values for the container's `--env KEY` flags, plus what the Docker
          # client itself needs to reach the daemon.
          env: spec.fetch("env").merge(Configuration.docker_client_env),
          command: DockerCli.run_command(spec),
          stdin_data: request.stdin_data,
          network: "grader").run
      ensure
        remove_container(spec.fetch("name")) if result.nil? || result.exit_status.nil?
      end
      result
    end

    def supervised_runner(request, env:, command:, stdin_data:, network:)
      Syrus::Host::ProcessRunner.new(
        env: env,
        command: command,
        mounts: request.mounts,
        network: network,
        # The limits are part of the container. Applying them again to the
        # short-lived client would constrain the transport, not the workload.
        resource_limits: nil,
        timeout: request.timeout,
        stdin_data: stdin_data,
        unsetenv_others: true,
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
      )
    end

    # This runner registers the process that actually runs a pinned image, so
    # it carries the digest: registration then checks revocation atomically
    # with launch, and a severe revocation can find the turn to terminate it.
    def runtime_image_attribution(request)
      policy = request.workload_policy
      digest = policy.runtime_image_digest if policy.respond_to?(:runtime_image_digest)
      digest.present? ? { "runtime_image_digest" => digest } : {}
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

    def docker_available?(request, policy)
      Configuration.docker_command_path.present? &&
        Configuration.docker_transport_available? &&
        bind_sources(request, policy).all? { |path| DockerCli.visible?(path) }
    end

    # Runtime images (pinned coworker images, built devcontainers) are pulled
    # into the worker's own engine by the Runtime Image Service, which the
    # broker's daemon cannot see; through the broker only images it can pull
    # itself are supported.
    def broker_available?(request, policy)
      return false if requested_runtime_image?(request) || devcontainer_build?(request)

      info = Broker.info
      !!(info && info.network?(policy.network.to_s) && bind_sources(request, policy).all? { |path| info.covers?(path) })
    end

    def bind_sources(request, policy)
      sources = request.mounts.declared_mounts.map(&:host_path)
      sources += policy.tool_paths
      sources << Configuration.mcp_socket_path if policy.mount_mcp_socket? && Configuration.mcp_socket_path.present?
      sources
    end

    def requested_runtime_image?(request)
      request.workload_policy.respond_to?(:runtime_image) && request.workload_policy.runtime_image.present?
    end

    def devcontainer_build?(request)
      spec = SeedImage.new(request).devcontainer
      spec.present? && spec.image.blank?
    end

    def seed_image_available_for?(request)
      return true if requested_runtime_image?(request)
      return true if Configuration.image.present?
      return false unless Configuration.devcontainer_enabled? && request.job&.repository

      if request.workflow
        return request.workflow.artifact(WorkflowArtifactContributor::ARTIFACT_KEY).present?
      end

      DevcontainerSpec.for_job(request.job).present?
    end
  end
end
