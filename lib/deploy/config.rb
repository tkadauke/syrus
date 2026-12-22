# frozen_string_literal: true

module Deploy
  # Every knob, resolved and validated before anything touches a cluster.
  #
  # Validation is eager on purpose. A malformed `ROLLOUT_TIMEOUT` used to be
  # discovered at the point of use, which on the unlucky ordering is after Flux
  # is suspended and half the pods have been replaced. Nothing here reads the
  # cluster, so there is no reason not to reject a bad environment while the
  # cluster is still untouched.
  class Config
    DEFAULT_REGISTRY = "ghcr.io/tkadauke/syrus"
    DEFAULT_WORKER_DEV_REGISTRY = "ghcr.io/tkadauke/syrus-worker-dev"
    DEFAULT_PLUGIN_REGISTRY_ROOT = "ghcr.io/tkadauke"

    DEFAULT_ROLLOUT_TARGETS = %w[
      deployment/syrus-web
      deployment/syrus-worker-home
      daemonset/syrus-worker-compute
      daemonset/syrus-worker-compute-large
      deployment/syrus-preview
    ].freeze

    DEFAULT_WORKER_WORKLOADS = %w[
      deployment/syrus-worker-home
      daemonset/syrus-worker-compute
      daemonset/syrus-worker-compute-large
    ].freeze

    Cluster = Struct.new(:label, :kubeconfig, :namespace, keyword_init: true)

    attr_reader :env, :staging, :production, :skip_build, :build_only, :dry_run,
      :dry_run_stream_path, :from_github, :github_revision

    def initialize(env: ENV, staging: true, production: true, skip_build: false,
                   build_only: false, dry_run: false, from_github: false, github_revision: nil)
      @env = env
      @staging = staging
      @production = production
      @build_only = build_only
      @dry_run = dry_run
      @from_github = from_github
      # The revision whose GitHub-built images to deploy. HEAD unless the
      # operator named one; meaningless without --from-github.
      @github_revision = from_github ? (github_revision.to_s.empty? ? "HEAD" : github_revision) : nil
      validate_image_source!(skip_build:)
      # A dry run must never need an image: "build nothing" is a far easier
      # property to be certain of than "classify every docker subcommand".
      # --from-github builds nothing by construction, so its dry run keeps
      # asking GitHub and the registry what a real one would find.
      @skip_build = skip_build || (dry_run && !from_github)
      @dry_run_stream_path = env["DRY_RUN_STREAM"].to_s.empty? ? nil : env["DRY_RUN_STREAM"]
      validate!
    end

    # --- images ---------------------------------------------------------

    def registry = fetch("REGISTRY", DEFAULT_REGISTRY)
    def worker_dev_registry = fetch("WORKER_DEV_REGISTRY", DEFAULT_WORKER_DEV_REGISTRY)
    def plugin_registry_root = fetch("SYRUS_PLUGIN_REGISTRY_ROOT", DEFAULT_PLUGIN_REGISTRY_ROOT)
    def ghcr_user = fetch("GHCR_USER", "tkadauke")
    def ghcr_token = fetch("GHCR_TOKEN", nil)

    def ghcr_token_file
      fetch("SYRUS_GHCR_TOKEN_FILE", File.join(Dir.home, ".config", "syrus", "ghcr-token"))
    end

    # Off by default, and the comment is the reason: exporting inline cache has
    # to record a compressed digest for every layer, so BuildKit gzips any
    # layer whose compressed form it does not already know. On the build VM
    # that is a ~3.7GB /rails layer, and one deploy spent 4491 of its 4497
    # export seconds in "preparing layers for inline cache" before it had to be
    # killed. What it buys is small anyway: these are plain `docker build` runs,
    # which export no intermediate stage layers, so a registry cache can only
    # serve the final stage -- whose layers are exactly the ones that change on
    # every code deploy. Worth turning on where the local BuildKit cache is cold.
    def inline_cache? = truthy?(fetch("SYRUS_DEPLOY_INLINE_CACHE", "0"))

    # The worker toolchain as its own, digest-tagged image (see
    # Images#ensure_worker_deps!). On by default; 0 builds the in-file stage.
    def worker_deps_image? = !truthy_off?(fetch("SYRUS_WORKER_DEPS_IMAGE", "1"))

    # Rebuild the toolchain image even though its Dockerfile text is
    # unchanged, to take newer upstream base images and packages.
    def worker_deps_refresh? = truthy?(fetch("SYRUS_WORKER_DEPS_REFRESH", "0"))

    def worker_deps_registry
      fetch("WORKER_DEPS_REGISTRY", worker_dev_registry.sub(/-dev\z/, "-deps"))
    end

    # --- images built on GitHub (--from-github) --------------------------
    # .github/workflows/deploy-images.yml builds this deploy's exact image set
    # on the dedicated self-hosted runner when dispatched; --from-github
    # dispatches that run (when the commit has none) and waits for it instead
    # of building on this machine (Deploy::GithubImages).

    def github_repository = fetch("SYRUS_GITHUB_REPOSITORY", "tkadauke/syrus")
    def github_images_workflow = fetch("SYRUS_GITHUB_IMAGES_WORKFLOW", "deploy-images.yml")

    # A cold build (toolchain image rebuilt, empty registry cache) has taken
    # about as long as the release spine's amd64 leg, ~35 minutes; a routine
    # code change is far less. The budget covers the cold case plus queueing.
    def github_images_timeout = duration("GITHUB_IMAGES_TIMEOUT", "60m")
    def github_images_poll_interval = duration("GITHUB_IMAGES_POLL_INTERVAL", "20s")

    # --- clusters -------------------------------------------------------

    def clusters
      list = []
      list << Cluster.new(label: "staging", kubeconfig: staging_kubeconfig, namespace: staging_namespace) if staging
      list << Cluster.new(label: "production", kubeconfig: production_kubeconfig, namespace: production_namespace) if production
      list
    end

    # Staging uses whatever kubectl already points at; production names its
    # file explicitly, which is what keeps two clusters from racing each other
    # through a shared current-context.
    def staging_kubeconfig
      fetch("SYRUS_STAGING_KUBECONFIG", env["KUBECONFIG"].to_s.empty? ? File.join(Dir.home, ".kube", "config") : env["KUBECONFIG"])
    end

    def production_kubeconfig
      fetch("SYRUS_PRODUCTION_KUBECONFIG", File.join(Dir.home, ".kube", "config-production"))
    end

    def staging_namespace = fetch("SYRUS_NAMESPACE_STAGING", "syrus-staging")
    def production_namespace = fetch("SYRUS_NAMESPACE_PRODUCTION", "syrus-production")

    def rollout_targets = words("SYRUS_DEPLOYMENTS", DEFAULT_ROLLOUT_TARGETS)
    def worker_workloads = words("SYRUS_WORKER_WORKLOADS", DEFAULT_WORKER_WORKLOADS)

    # --- rollout --------------------------------------------------------

    # What this has to cover is pod startup, which is dominated by the
    # worker-dev image pull; the pre-pull phase removes most of it. It is not
    # about draining: a workload that surges new pods (maxSurge) counts as
    # rolled once they are ready, while old pods keep finishing in-flight Runs
    # for up to their SOLID_QUEUE_SHUTDOWN_TIMEOUT. The deploy never waits for
    # that, and Verifications only asks pods that are not terminating.
    def rollout_timeout = duration("ROLLOUT_TIMEOUT", "15m")
    def rollout_poll_interval = duration("ROLLOUT_POLL_INTERVAL", "5s")
    def rollout_report_interval = duration("ROLLOUT_STALL_DIAGNOSE_INTERVAL", "90s")
    def rollout_verbose? = truthy?(fetch("ROLLOUT_VERBOSE_DIAGNOSTICS", "false"))

    # --- pre-pull -------------------------------------------------------

    def prepull? = !truthy_off?(fetch("PREPULL", "1"))

    # One pull's wall clock plus contention for the uplink, not one per node:
    # every compute node fetches the image at the same time.
    def prepull_timeout = duration("PREPULL_TIMEOUT", "12m")
    def prepull_daemonset = fetch("SYRUS_PREPULL_DAEMONSET", "syrus-image-prepull")

    # --- migrations -----------------------------------------------------

    # Scheduling, pulling the image and booting Rails. Short on purpose: a
    # migration pod that cannot be scheduled or cannot pull is a failure to
    # report now, not something to sit out for half an hour.
    def migration_start_timeout = duration("MIGRATION_START_TIMEOUT", "5m")

    # Actually applying migrations, which is legitimately long. Syrus has
    # shipped single data migrations that rewrote tens of thousands of rows,
    # and the old implementation's one shared ten-minute budget failed the
    # deploy over one of them -- then rolled production back -- while the
    # migration itself was running correctly. DB_PREPARE_TIMEOUT is honoured as
    # the alias operators already know, because raising it is exactly how that
    # incident was worked around by hand.
    def migration_run_timeout
      legacy = env["DB_PREPARE_TIMEOUT"]
      return Duration.seconds(legacy, name: "DB_PREPARE_TIMEOUT") unless legacy.to_s.empty?

      duration("MIGRATION_RUN_TIMEOUT", "30m")
    end

    # Kubernetes must not kill the Job before this script decides to. The slack
    # covers the gap between the Job starting and the first poll observing it.
    def migration_deadline_seconds
      migration_start_timeout + migration_run_timeout + 120
    end

    # Only ActiveRecord::ConcurrentMigrationError is retried. Rails takes a
    # MySQL advisory lock around migrations, and the web pod's own db-prepare
    # initContainer runs on every replica at every boot -- so a Flux reconcile,
    # an eviction or simply both replicas booting together makes the loser die
    # with that error. It means "someone else is already doing exactly this
    # work", which is transient by construction. A real migration failure still
    # fails the deploy on the first attempt.
    def migration_attempts = integer("DB_PREPARE_ATTEMPTS", 4)
    def migration_retry_delay = duration("DB_PREPARE_RETRY_DELAY", "20s")

    # --- flux -----------------------------------------------------------

    def flux_namespace = fetch("FLUX_NAMESPACE", "flux-system")
    def flux_kustomization = fetch("FLUX_KUSTOMIZATION", "apps")
    def flux_suspend_slack = duration("FLUX_SUSPEND_SLACK", "5m")
    def flux_watchdog_image = fetch("FLUX_WATCHDOG_IMAGE", "alpine/k8s:1.31.13")
    def flux_image_field_manager = fetch("FLUX_IMAGE_FIELD_MANAGER", "flux-client-side-apply")

    # Flux's kustomize-controller strips fields that kubectl's own field
    # managers set on the objects it applies, on every reconcile of their
    # parent. A deploy's suspension and ownership annotations written with a
    # plain `kubectl patch` were removed mid-rollout that way, and the deploy
    # then rolled itself back. Every write to a Flux-managed object uses the
    # field manager the flux CLI uses, which Flux leaves in place.
    def flux_field_manager = flux_image_field_manager
    # The Helm release that owns the workloads, when the chart deploys them.
    def helm_release = fetch("HELM_RELEASE", "syrus")
    # The ConfigMap the HelmRelease reads image.tag from. The deploy owns it;
    # the infrastructure repository never commits it.
    def helm_image_values_configmap = fetch("HELM_IMAGE_VALUES_CONFIGMAP", "syrus-image-tag")

    def flux_suspend_ttl_override
      value = env["FLUX_SUSPEND_TTL"]
      return nil if value.to_s.empty?

      Integer(value, 10)
    rescue ArgumentError, TypeError
      raise UsageError.new("FLUX_SUSPEND_TTL must be an integer number of seconds")
    end

    # Every bounded phase that runs while Flux is suspended, plus one rollout
    # timeout for the unbounded setup and verification work and for scheduling
    # overhead. Computed after the cluster's real targets are discovered, so
    # optional and plugin workloads extend the watchdog instead of quietly
    # eating its safety margin.
    def flux_suspend_budget_seconds(rollout_target_count)
      (prepull? ? prepull_timeout : 0) +
        migration_start_timeout + migration_run_timeout +
        (rollout_target_count + 1) * rollout_timeout +
        flux_suspend_slack
    end

    # --- other cluster-side controls ------------------------------------

    # --- native macOS workers ---------------------------------------------
    # Every deploy updates them (Deploy::MacosWorkers). Off only for an
    # installation that has no Mac workers.
    def macos_workers? = !truthy_off?(fetch("SYRUS_DEPLOY_MACOS_WORKERS", "1"))
    def macos_workers_cluster = fetch("SYRUS_MACOS_WORKERS_CLUSTER", "production")
    def macos_app_host
      host = fetch("SYRUS_APP_HOST", "").strip
      return host if host.empty? || host.match?(%r{\Ahttps?://}i)

      "https://#{host}"
    end

    def macos_api_token_file = File.expand_path(fetch("SYRUS_API_TOKEN_FILE", "~/.config/syrus/api-token"))

    def macos_api_token
      token = fetch("SYRUS_API_TOKEN", "").strip
      return token unless token.empty?

      File.file?(macos_api_token_file) ? File.read(macos_api_token_file).strip : ""
    end

    def macos_signing_key_file
      File.expand_path(fetch("SYRUS_MACOS_UPDATE_SIGNING_KEY_FILE", "~/.config/syrus/macos-worker-update-signing.pem"))
    end

    def macos_worker_update_timeout = duration("MACOS_WORKER_UPDATE_TIMEOUT", "15m")
    def macos_worker_update_poll_interval = duration("MACOS_WORKER_UPDATE_POLL_INTERVAL", "10s")

    def mysql_backup_cronjob = fetch("MYSQL_BACKUP_CRONJOB", "syrus-mysql-backup")
    def mysql_backup_drain_timeout = duration("MYSQL_BACKUP_DRAIN_SECONDS", "30s")

    private

    def fetch(key, default)
      value = env[key]
      value.to_s.empty? ? default : value
    end

    def words(key, default)
      value = env[key]
      value.to_s.empty? ? default : value.split
    end

    def duration(key, default)
      Duration.seconds(fetch(key, default), name: key)
    end

    def integer(key, default)
      Integer(fetch(key, default.to_s), 10)
    rescue ArgumentError, TypeError
      raise UsageError.new("#{key} must be an integer")
    end

    def truthy?(value)
      %w[1 true yes on].include?(value.to_s.strip.downcase)
    end

    def truthy_off?(value)
      %w[0 false no off].include?(value.to_s.strip.downcase)
    end

    # The three image sources are exclusive. --skip-build trusts tags some
    # earlier run pushed and checks only that they exist; --from-github checks
    # that GitHub built them for this commit and that the registry still holds
    # exactly those digests, so combining the two would silently drop the
    # stronger check. --build-only with --from-github would build nothing.
    def validate_image_source!(skip_build:)
      return unless from_github

      raise UsageError.new("--from-github and --skip-build are exclusive") if skip_build
      raise UsageError.new("--from-github and --build-only are exclusive (--from-github has GitHub build the images)") if build_only
    end

    # Touch every duration and integer once, here, so a malformed one is
    # rejected now rather than mid-rollout.
    def validate!
      rollout_timeout
      rollout_poll_interval
      rollout_report_interval
      prepull_timeout
      migration_start_timeout
      migration_run_timeout
      migration_attempts
      migration_retry_delay
      flux_suspend_slack
      flux_suspend_ttl_override
      mysql_backup_drain_timeout
      macos_worker_update_timeout
      macos_worker_update_poll_interval
      github_images_timeout
      github_images_poll_interval
    rescue Duration::Invalid => e
      raise UsageError.new(e.message)
    end
  end
end
