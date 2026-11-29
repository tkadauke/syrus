# frozen_string_literal: true

module Deploy
  # Argument parsing and the help text, kept away from the orchestration so
  # both can be read without the other.
  class CLI
    USAGE = <<~TEXT
      bin/deploy — build this revision and roll it out to K3s.

      Builds HEAD as two linux/amd64 images — syrus (web pod, Dockerfile
      target=app) and syrus-worker-dev (worker pods, target=worker-dev, with
      mise and the multi-language toolchain) — plus one service image per
      container-backed plugin, pushes them to GHCR at :<sha> and :latest, and
      rolls out staging and production.

      Usage:
        bin/deploy                 both clusters (default)
        bin/deploy --staging       staging only
        bin/deploy --production    production only
        bin/deploy --build-only    build and push images, skip the rollout
        bin/deploy --skip-build    assume the images are already pushed
        bin/deploy --from-github [SHA]
                                   build nothing here: wait for GitHub's
                                   Deploy images run for SHA (default HEAD,
                                   which must be pushed), verify the digests
                                   it recorded, then roll out as usual
        bin/deploy --build-locally build the images on this machine even when
                                   SYRUS_DEPLOY_FROM_GITHUB=1 makes
                                   --from-github the default
        bin/deploy --dry-run       change nothing; print the command stream
                                   this deploy would run (implies --skip-build)

      Credentials:
        Reads the GHCR token from $GHCR_TOKEN or ~/.config/syrus/ghcr-token
        (chmod 600). It is never printed, and never passed as an argument, so
        it cannot reach the dry run's command stream.

      Timeouts, all accepting seconds or a compound duration such as 1h30m:
        MIGRATION_START_TIMEOUT    scheduling, image pull and boot      (5m)
        MIGRATION_RUN_TIMEOUT      applying migrations                  (30m)
        ROLLOUT_TIMEOUT            one workload's rollout               (15m)
        PREPULL_TIMEOUT            warming the worker image per node    (12m)
        FLUX_SUSPEND_TTL           watchdog auto-resume (default: computed)

      macOS workers:
        Every deploy that includes production also updates the native macOS
        workers: it builds and signs the Mac worker release for this revision
        before any cluster changes, activates it after production's migrations,
        and waits for every live Mac worker to run it. A Mac worker that does not
        catch up within MACOS_WORKER_UPDATE_TIMEOUT (15m) fails the deploy; the
        cluster rollout is not rolled back. Needs SYRUS_APP_HOST (the production
        Syrus URL), an admin API token ($SYRUS_API_TOKEN or
        ~/.config/syrus/api-token), and the release signing key
        (~/.config/syrus/macos-worker-update-signing.pem, or
        $SYRUS_MACOS_UPDATE_SIGNING_KEY_FILE). SYRUS_DEPLOY_MACOS_WORKERS=0 skips
        it, for an installation without Mac workers.

      Images built on GitHub (--from-github):
        .github/workflows/deploy-images.yml builds this deploy's image set
        natively on the dedicated self-hosted runner, on dispatch only.
        --from-github needs the gh CLI logged in to GitHub. It finds the
        newest run for the commit and reuses it if it succeeded; dispatches
        one (gh workflow run) if the commit has none; fails at once with the
        run's link and the rerun command if it failed, never retriggering it;
        and otherwise waits for it:
        GITHUB_IMAGES_TIMEOUT          waiting for the GitHub build      (60m)
        GITHUB_IMAGES_POLL_INTERVAL    how often to ask                  (20s)
        SYRUS_GITHUB_REPOSITORY        owner/repo              (tkadauke/syrus)
        These images are tagged with the commit's first 10 hex digits. Before
        anything is pinned, every <registry>:<sha> must resolve to exactly the
        digest the GitHub run recorded; :latest is then retagged to it in the
        registry (no layer upload). Building locally stays the default;
        SYRUS_DEPLOY_FROM_GITHUB=1 makes --from-github the default (for HEAD)
        unless --build-locally, --skip-build or --build-only is given.

      DRY_RUN_STREAM=path captures the dry run's command stream to a file for
      diffing. The previous bash implementation is kept as bin/deploy-legacy
      and takes the same flags.

      After a successful build and push, stale local image tags and unused
      BuildKit cache are pruned. Disable with SYRUS_DOCKER_POST_BUILD_PRUNE=0;
      set the free-space target with SYRUS_DOCKER_POST_BUILD_MIN_FREE_SPACE=20gb.

      The worker toolchain is reused from a digest-tagged image in GHCR so code
      deploys rebuild only the code layers. SYRUS_WORKER_DEPS_REFRESH=1 rebuilds
      it; SYRUS_WORKER_DEPS_IMAGE=0 builds the in-file stage instead.
    TEXT

    class << self
      # Returns a Config, or :help.
      def parse(argv, env: ENV)
        staging = true
        production = true
        skip_build = false
        build_only = false
        dry_run = false
        from_github = false
        build_locally = false
        github_revision = nil

        args = argv.dup
        until args.empty?
          arg = args.shift
          case arg
          when "--staging"     then production = false
          when "--production"  then staging = false
          when "--build-only"  then build_only = true
          when "--skip-build"  then skip_build = true
          when "--dry-run"     then dry_run = true
          when "--build-locally" then build_locally = true
          when "--from-github"
            from_github = true
            # The SHA is optional: it is whatever follows, unless that is
            # another flag.
            github_revision = args.shift if args.first && !args.first.start_with?("-")
          when /\A--from-github=(.+)\z/
            from_github = true
            github_revision = Regexp.last_match(1)
          when "-h", "--help"  then return :help
          else raise UsageError.new("unknown argument: #{arg}", detail: "see bin/deploy --help")
          end
        end

        if build_locally && from_github
          raise UsageError.new("--from-github and --build-locally are exclusive")
        end

        # The operator's switch for the default image source. Every flag that
        # names a local source (--build-locally, or the --skip-build and
        # --build-only modes, which only make sense locally) wins over it.
        if !from_github && !build_locally && !skip_build && !build_only &&
            %w[1 true yes on].include?(env["SYRUS_DEPLOY_FROM_GITHUB"].to_s.strip.downcase)
          from_github = true
        end

        Config.new(
          env: env, staging: staging, production: production,
          skip_build: skip_build, build_only: build_only, dry_run: dry_run,
          from_github: from_github, github_revision: github_revision
        )
      end
    end
  end
end
