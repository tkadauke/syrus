# frozen_string_literal: true

require "json"
require "tmpdir"

module Deploy
  # Builds bin/deploy's image set on a GitHub runner (bin/build-deploy-images,
  # called from the shared build spine's build-backend job when
  # .github/workflows/deploy-images.yml asks for the deploy image set).
  #
  # It is the same set, under the same names and tags, as a local
  # `bin/deploy` build, because the names come from the same place: Config's
  # registries, Images#plugin_images (the shared syrus_plugin_images helper),
  # and the DockerfileStages digest that keys the worker toolchain image.
  # What differs is only how the bytes are produced -- natively, with a
  # registry build cache, pushed from inside GitHub's network.
  #
  # Every image is pushed by digest first and tagged `<registry>:<sha>` only
  # once all of them built and the worker image passed its native-build smoke
  # check, so a tag existing means the whole set is good. No channel tag is
  # touched: `:deployed` means "what was last deployed", and --from-github moves
  # it when it deploys (Deploy::GithubImages). `:latest` is release.yml's.
  #
  # Two image sets:
  #
  # - "deploy": bin/deploy's set -- the web image (target `app`), the worker
  #   image (`worker-dev`) and the plugin images, tagged <sha>.
  # - "cluster": what the homelab clusters' Flux deploys
  #   (.github/workflows/cluster-images.yml). One image for web and workers,
  #   the worker image under its public name syrus-backend, plus the plugin
  #   images, all in the Config's registries (bin/build-deploy-images points
  #   them at the home registry). Every image gets <sha> and
  #   v<UTC landing time>-<sha>, the tag Flux image policies sort on.
  class CiImages
    IMAGE_SETS = %w[deploy cluster].freeze

    attr_reader :config, :repo, :shell, :reporter, :arch, :release_cache_prefix, :keep_build_cache, :image_set

    # Build cache entries a kept cache still drops: older than a week, they
    # belong to commits long since deployed.
    KEPT_CACHE_MAX_AGE = "168h"

    # +release_cache_prefix+ is the release spine's registry cache (the
    # backend legs write `<prefix>-<arch>`). It is read, never written: the
    # deploy build writes its own cache refs, so a deploy can never evict the
    # warm cache the next release depends on.
    #
    # +keep_build_cache+ is for the dedicated self-hosted runner, whose
    # BuildKit state outlives the run and whose disk has room for it and the
    # pulled worker image at once: the smoke check then drops only stale
    # cache instead of all of it.
    def initialize(config:, repo:, shell:, reporter:, arch: "amd64", release_cache_prefix: nil, keep_build_cache: false,
      image_set: "deploy")
      raise ArgumentError, "unknown image set #{image_set.inspect} (#{IMAGE_SETS.join(", ")})" unless IMAGE_SETS.include?(image_set)

      @image_set = image_set
      @config = config
      @repo = repo
      @shell = shell
      @reporter = reporter
      @arch = arch
      @release_cache_prefix = release_cache_prefix.to_s.empty? ? nil : release_cache_prefix
      @keep_build_cache = keep_build_cache
    end

    def platform = "linux/#{arch}"
    def sha = repo.sha
    def cluster? = image_set == "cluster"

    # The sortable tag a cluster's image policy picks the newest build by.
    def cluster_tag = "v#{repo.committed_at_stamp}-#{sha}"

    def tags = cluster? ? [ sha, cluster_tag ] : [ sha ]

    def images
      @images ||= Images.new(config:, repo:, shell:, reporter:)
    end

    # Builds, pushes and tags every image; returns the manifest
    # Deploy::GithubImages reads back.
    def call
      deps = ensure_worker_deps!
      digests = {}
      digests[config.registry] = build_target!("app", config.registry) unless cluster?
      digests[config.worker_dev_registry] = build_target!(
        "worker-dev", config.worker_dev_registry, extra: [ "--build-arg", "WORKER_DEPS_IMAGE=#{deps}" ]
      )
      images.plugin_images.each { |dir, registry| digests[registry] = build_plugin!(dir, registry) }
      smoke!(digests)

      digests.each { |registry, digest| tags.each { |tag| tag!(registry, digest, tag) } }
      manifest
    end

    def registries
      cluster? ? [ config.worker_dev_registry, *images.plugin_registries ] : images.all_registries
    end

    def manifest
      {
        "schema" => GithubImages::MANIFEST_SCHEMA,
        "image_set" => image_set,
        "commit" => repo.commit,
        "tag" => sha,
        **(cluster? ? { "cluster_tag" => cluster_tag } : {}),
        "platform" => platform,
        "images" => registries.to_h do |registry|
          digest = RegistryDigest.of(shell, "#{registry}:#{sha}")
          raise Failure.new("#{registry}:#{sha} is not in the registry after tagging") if digest.nil?

          [ registry, { "digest" => digest } ]
        end
      }
    end

    private

    # The toolchain image is keyed by the Dockerfile text it is built from, so
    # it is reused across commits exactly as a local deploy reuses it -- and
    # nodes keep the toolchain layers they already pulled.
    def ensure_worker_deps!
      key = DockerfileStages.from_file("Dockerfile").digest("worker-deps")
      registry = config.worker_deps_registry
      image = "#{registry}:#{key}"

      if !config.worker_deps_refresh? && RegistryDigest.of(shell, image)
        reporter.step("#{image}: toolchain unchanged; reusing the registry image")
        return image
      end

      reporter.step("#{image} build (#{platform}, target=worker-deps)")
      result = shell.docker_lib(
        "syrus_docker_buildx_image", "worker-deps", sha,
        "--platform", platform, "--provenance=false", "--sbom=false",
        *cache_args(registry, release: true), "--tag", image, "--push", "."
      )
      raise Failure.new("#{image} build failed") unless result.success?
      raise Failure.new("#{image} is not in the registry -- the push did not land") unless RegistryDigest.of(shell, image)

      image
    end

    # Same build arguments as Images#build!, so a GitHub-built image reports
    # the same version metadata a locally built one does.
    def build_target!(target, registry, extra: [])
      reporter.step("#{registry}:#{sha} build (#{platform}, target=#{target})")
      with_metadata(registry) do |metadata|
        shell.docker_lib(
          "syrus_docker_buildx_image", target, sha,
          "--version=#{repo.release_version}", "--version-description=#{repo.version_description}",
          "--platform", platform, "--provenance=false", "--sbom=false",
          *cache_args(registry, release: true), *extra, *revision_label,
          "--output", "type=image,name=#{registry},push-by-digest=true,name-canonical=true,push=true",
          "--metadata-file", metadata, "."
        )
      end
    end

    def build_plugin!(dir, registry)
      reporter.step("#{registry}:#{sha} build (#{platform})")
      with_metadata(registry) do |metadata|
        shell.stream_write([
          "docker", "buildx", "build", "--platform", platform, "--provenance=false", "--sbom=false",
          *cache_args(registry, release: false), *revision_label,
          "--output", "type=image,name=#{registry},push-by-digest=true,name-canonical=true,push=true",
          "--metadata-file", metadata, dir
        ])
      end
    end

    # The commit every image was built from, as the OCI revision label: the
    # homelab's deploy tagger reads it to tag the commit each cluster runs
    # (a tag names only a short sha).
    def revision_label = [ "--label", "org.opencontainers.image.revision=#{repo.commit}" ]

    # Runs one build that writes BuildKit's metadata file and returns the
    # digest it pushed.
    def with_metadata(registry)
      Dir.mktmpdir("syrus-ci-image") do |dir|
        metadata = File.join(dir, "metadata.json")
        result = yield metadata
        raise Failure.new("#{registry}:#{sha} build failed") unless result.success?

        digest = File.file?(metadata) ? JSON.parse(File.read(metadata))["containerimage.digest"] : nil
        raise Failure.new("#{registry}:#{sha} build reported no pushed digest") if digest.to_s.empty?

        digest
      end
    end

    # The same check a local build runs before it pushes: the toolchain layer
    # survived and the image can still compile a native extension.
    #
    # Last among the builds, after BuildKit's local cache is dropped: the
    # cache is already exported to the registry, and a hosted runner's disk
    # has to hold the pulled worker image (~12GB) on its own. A kept cache
    # (the self-hosted runner) loses only its stale entries.
    def smoke!(digests)
      worker_ref = "#{config.worker_dev_registry}@#{digests.fetch(config.worker_dev_registry)}"
      prune = if keep_build_cache
        [ "docker", "buildx", "prune", "--force", "--filter", "until=#{KEPT_CACHE_MAX_AGE}" ]
      else
        [ "docker", "buildx", "prune", "--all", "--force" ]
      end
      shell.stream_write(prune)
      # One image for web and workers in the cluster set: no second image to
      # compare Muse against.
      app_ref = "#{config.registry}@#{digests.fetch(config.registry)}" unless cluster?
      [ app_ref, worker_ref ].compact.each do |ref|
        pull = shell.stream_write([ "docker", "pull", "--platform", platform, ref ])
        raise Failure.new("#{ref} could not be pulled for the smoke check") unless pull.success?
      end

      native = shell.docker_lib("syrus_worker_native_build_smoke", worker_ref)
      raise Failure.new("#{config.worker_dev_registry}:#{sha} cannot compile a native extension") unless native.success?
      return if cluster?

      muse = shell.docker_lib("syrus_muse_runtime_smoke", app_ref, worker_ref)
      raise Failure.new("app and worker-dev images do not contain the same usable Muse runtime") unless muse.success?
    end

    def tag!(registry, digest, tag)
      reporter.step("#{registry}:#{tag} → #{digest}")
      result = shell.stream_write([
        "docker", "buildx", "imagetools", "create", "--tag", "#{registry}:#{tag}", "#{registry}@#{digest}"
      ])
      raise Failure.new("#{registry}:#{tag} could not be tagged") unless result.success?
    end

    # One mode=max cache per image and arch, written only by this build.
    # cache-to failures are ignored: a cache that cannot be written must not
    # fail a build that otherwise succeeded.
    def cache_args(registry, release:)
      own = "#{registry}:buildcache-deploy-#{arch}"
      args = [ "--cache-from", "type=registry,ref=#{own}" ]
      args += [ "--cache-from", "type=registry,ref=#{release_cache_prefix}-#{arch}" ] if release && release_cache_prefix
      args + [ "--cache-to", "type=registry,ref=#{own},mode=max,ignore-error=true" ]
    end
  end
end
