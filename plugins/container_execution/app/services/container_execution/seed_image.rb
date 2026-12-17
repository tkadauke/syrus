require "open3"
require "digest"
require "pathname"
require "timeout"
require "json"

module ContainerExecution
  class SeedImage
    class BuildError < StandardError; end

    BUILD_TIMEOUT = 15.minutes
    BUILD_LOCK_TIMEOUT = BUILD_TIMEOUT + 5.minutes
    BUILD_LOCK_POLL_INTERVAL = 0.25

    # Stands in for a SolidQueue::Job so two Workflows building the same
    # devcontainer revision serialize on one semaphore key.
    #
    # `acquired_semaphore_id` and `acquired_concurrency_limit` are what Solid
    # Queue 1.7.2 reads when releasing a slot, so a job credits the exact
    # semaphore row it took one from. They exist on SolidQueue::Job, not on a
    # stand-in, and `signal` here is unrescued -- so without them a successful
    # build raised NoMethodError on its way out and seeding failed outright.
    # nil selects the gem's documented fallback: release by key, against the
    # configured limit.
    BuildLock = Data.define(:concurrency_key) do
      def concurrency_limit = 1
      def concurrency_duration = BUILD_LOCK_TIMEOUT
      def acquired_semaphore_id = nil
      def acquired_concurrency_limit = nil
    end

    SOURCE_KIND = "devcontainer".freeze
    OWNER_KIND = "devcontainer".freeze
    RESOLUTION_ARTIFACT_KEY = "container_execution_image_resolution".freeze

    def initialize(request, runner: Open3, semaphore: SolidQueue::Semaphore, sleeper: ->(duration) { sleep(duration) },
                   images: Syrus::Host::RuntimeImages)
      @request = request
      @runner = runner
      @semaphore = semaphore
      @sleeper = sleeper
      @images = images
    end

    # Returns the image reference to run. Any worker lease taken for a
    # published image is released before returning, so callers that run the
    # image should use #with_image instead.
    def resolve
      with_image { |reference| reference }
    end

    # Yields the image reference to run and keeps a published image leased
    # on this worker until the block returns, so cache eviction cannot remove
    # it mid-run.
    def with_image(&block)
      return with_requested_runtime_image(&block) if requested_runtime_image

      spec = devcontainer
      return yield Configuration.image unless spec
      # The broker pulls into its own daemon; the worker has none to pull into.
      return yield spec.image if spec.image && Configuration.broker?
      return yield pull(spec.image, spec) if spec.image
      raise BuildError, "building a devcontainer is not supported through the execution broker" if Configuration.broker?

      unless @images.available?
        raise BuildError,
          "a Runtime Image Service registry is required to build repository devcontainers; configure the OCI registry or declare an external image"
      end

      with_published_image(spec, &block)
    end

    # The repository's devcontainer declaration, when one applies.
    def devcontainer
      return unless Configuration.devcontainer_enabled? && request.job&.repository

      if request.workflow
        artifact = request.workflow.artifact(WorkflowArtifactContributor::ARTIFACT_KEY)
        return unless artifact.present?

        return DevcontainerSpec::Result.new(
          config: artifact.fetch("config"),
          source: artifact.fetch("source"),
          revision: artifact.fetch("revision")
        )
      end

      DevcontainerSpec.for_job(request.job)
    end

    private

    attr_reader :request, :runner, :semaphore, :sleeper

    def requested_runtime_image
      request.workload_policy&.runtime_image if request.workload_policy&.respond_to?(:runtime_image)
    end

    def with_requested_runtime_image
      image = requested_runtime_image
      expected = request.workload_policy.runtime_image_digest
      unless image&.pullable? && image.digest == expected
        raise BuildError, "requested immutable runtime image is unavailable or changed"
      end

      @images.acquire(image, provider: request.chat_session&.effective_chat_provider,
        validate_runtime_abi: true) { |reference| yield reference }
    end


    # Externally declared images keep the reference the repository wrote. The
    # immutable digest the engine holds for it is recorded on the Workflow so
    # the exact content that ran is known.
    def pull(image, spec)
      run_docker!("pull", image) unless image_present?(image)
      record_resolution(image, spec)
      image
    end

    def record_resolution(image, spec)
      digest = local_repo_digest(image)
      return unless digest && request.workflow.respond_to?(:set_artifact!)

      request.workflow.set_artifact!(RESOLUTION_ARTIFACT_KEY, {
        "reference" => image, "digest" => digest, "source" => spec.source, "revision" => spec.revision
      })
    end

    def local_repo_digest(image)
      stdout, _stderr, status = runner.capture3(Configuration.docker_command_path, "image", "inspect", "--format", "{{json .RepoDigests}}", image)
      return unless status.success?

      name = image.split("@").first.sub(/:[^:\/]+\z/, "")
      digests = Array(JSON.parse(stdout.to_s.strip)).map(&:to_s)
      (digests.find { |entry| entry.start_with?("#{name}@") } || digests.first).to_s.split("@", 2)[1]
    rescue JSON::ParserError
      nil
    end

    # Built devcontainers are published once per repository revision and
    # devcontainer fingerprint; every worker pulls the digest instead of
    # rebuilding into its own image store.
    def with_published_image(spec, &block)
      published = published_image(spec)
      unless published
        with_build_lock(spec) do
          published = published_image(spec) || build_and_publish(spec)
        end
      end
      @images.acquire(published, &block)
    end

    def published_image(spec)
      @images.find(owner_kind: OWNER_KIND, owner_ref: owner_ref, source_kind: SOURCE_KIND, source_ref: source_ref(spec))
    end

    def build_and_publish(spec)
      tag = "syrus-devcontainer-build:#{spec.fingerprint.first(24)}"
      build_image(spec, tag)
      @images.publish_local(
        local_reference: tag, owner_kind: OWNER_KIND, owner_ref: owner_ref, source_kind: SOURCE_KIND,
        source_ref: source_ref(spec), source_digest: "sha256:#{spec.fingerprint}",
        provenance: { "repository_id" => request.job.repository.id, "revision" => spec.revision,
                      "fingerprint" => spec.fingerprint, "source" => spec.source }
      )
    end

    def owner_ref = "repo-#{request.job.repository.id}"
    def source_ref(spec) = "rev-#{spec.revision.to_s.first(40)}-#{spec.fingerprint.first(24)}"

    def build_image(spec, tag)
      build_config = spec.build.is_a?(Hash) ? spec.build : {}
      spec_directory = File.dirname(spec.source)
      dockerfile = build_config.fetch("dockerfile", "Dockerfile")
      context = build_config.fetch("context", ".")
      dockerfile_path = docker_host_path(workspace_path(spec_directory, dockerfile))
      context_path = docker_host_path(workspace_path(spec_directory, context))
      args = build_config.fetch("args", {}).flat_map { |key, value| [ "--build-arg", "#{key}=#{value}" ] }
      run_docker!("build", "--tag", tag, "--file", dockerfile_path, *args, context_path)
    end

    def with_build_lock(spec)
      lock = BuildLock.new("devcontainer_build:fleet:#{request.job.repository.id}:#{spec.revision}")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + BUILD_LOCK_TIMEOUT
      acquired = false

      until acquired = semaphore.wait(lock)
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise BuildError, "timed out waiting for another Workflow to build the devcontainer seed image"
        end
        sleeper.call(BUILD_LOCK_POLL_INTERVAL)
      end

      yield
    ensure
      semaphore.signal(lock) if acquired
    end

    def workspace_path(base, relative)
      root = Pathname.new(workspace_root).expand_path
      candidate = root.join(base, relative).cleanpath
      unless candidate == root || candidate.to_s.start_with?("#{root}#{File::SEPARATOR}")
        raise BuildError, "devcontainer build path escapes the repository workspace"
      end
      candidate.to_s
    end

    def workspace_root
      mount = request.mounts&.declared_mounts&.find { |candidate| candidate.include?(request.chdir) }
      mount&.host_path || request.chdir
    end

    def docker_host_path(worker_path)
      Configuration.host_path_for(worker_path) ||
        raise(BuildError, "devcontainer build path is not visible to the Docker host: #{worker_path}")
    end

    def image_present?(image)
      _stdout, _stderr, status = runner.capture3(Configuration.docker_command_path, "image", "inspect", image)
      status.success?
    end

    def run_docker!(*arguments)
      stdout, stderr, status = Timeout.timeout(BUILD_TIMEOUT) do
        runner.capture3(Configuration.docker_command_path, *arguments)
      end
      return if status.success?

      detail = stderr.presence || stdout.presence || "Docker exited with status #{status.exitstatus}"
      raise BuildError, detail.to_s.strip
    rescue Timeout::Error
      raise BuildError, "Docker seed-image operation timed out after #{BUILD_TIMEOUT.to_i} seconds"
    end
  end
end
