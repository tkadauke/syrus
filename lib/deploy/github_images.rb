# frozen_string_literal: true

require "json"
require "tmpdir"

module Deploy
  # `bin/deploy --from-github`: take the images GitHub built for a commit
  # instead of building them here.
  #
  # A local build is linux/amd64 under emulation on the operator's Mac.
  # .github/workflows/deploy-images.yml builds the same image set natively, on
  # the dedicated self-hosted amd64 runner with a warm build cache, when it is
  # dispatched for a commit -- which this class does on demand. What is left
  # for this machine is the cluster half, which is all it ever needed to do.
  #
  # Nothing here builds or uploads an image. In order:
  #
  #   1. The commit must be on GitHub -- an unpushed commit has no build.
  #   2. Find that commit's Deploy images run, dispatching one if the commit
  #      has none yet, and wait for it. A succeeded run is reused as it is. A
  #      failed or cancelled run stops the deploy at once with a link to it and
  #      the rerun command; it is never retriggered behind the operator's back,
  #      since a second attempt at a broken build is usually the same failure a
  #      build later. A run still in progress is reported while it is waited
  #      for; a run that never appears within the budget is a timeout that says
  #      how to start one.
  #   3. Read the run's image manifest -- the digest GitHub tagged for every
  #      registry -- and check it names this commit and this deploy's image set.
  #   4. Ask the registry what each `<registry>:<tag>` resolves to now and
  #      require exactly the digest GitHub recorded. The pins that follow name
  #      those tags, so this is the check that what rolls out is what GitHub
  #      built for this commit.
  #   5. Point the channel tag (Images::CHANNEL_TAG, never `:latest`) at those
  #      digests, as a local build's push does. That
  #      is a registry-side retag of manifests already there: no layer moves.
  class GithubImages
    # The workflow names every run after the full commit it builds (run-name),
    # because a dispatched run's head_sha is the branch head, not the commit it
    # was asked to build.
    RUN_TITLE_PREFIX = "Deploy images "
    ARTIFACT = "deploy-images"
    MANIFEST_FILE = "deploy-images.json"
    MANIFEST_SCHEMA = 1
    PLATFORM = "linux/amd64"

    attr_reader :config, :repo, :shell, :reporter, :waiter, :images

    def initialize(config:, repo:, shell:, reporter:, waiter:, images:)
      @config = config
      @repo = repo
      @shell = shell
      @reporter = reporter
      @waiter = waiter
      @images = images
      @announced_run = nil
      @dispatched = false
    end

    def ensure_available!
      images.login!
      assert_pushed!
      reporter.step("waiting for GitHub to build #{sha} (#{config.github_images_workflow}, commit #{commit})")

      manifest = await_build
      return if manifest.nil?

      verify_digests!(manifest)
      move_channel_tag!(manifest)
      reporter.ok("images for #{sha} come from GitHub run #{manifest.fetch("run_url", "?")}; nothing built or pushed here")
    end

    private

    def sha = repo.sha
    def commit = repo.commit
    def gh_repo = config.github_repository

    def assert_pushed!
      result = shell.read([ "gh", "api", "repos/#{gh_repo}/commits/#{commit}", "--jq", ".sha" ], label: "gh")
      return if result.success? && result.out.strip == commit

      raise Failure.new(
        "#{sha} is not on GitHub (#{gh_repo}) -- push it first; --from-github deploys what GitHub built",
        detail: [ result.stderr.to_s.strip, "gh must be installed and logged in (gh auth status)." ].reject(&:empty?).join("\n")
      )
    end

    # Returns the run's manifest once its images are in the registry. A dry
    # run asks once and does not wait: its job is the command stream, and a
    # build still in progress is reported rather than sat out.
    def await_build
      manifest = nil
      if shell.dry_run?
        verdict = build_verdict { |found| manifest = found }
        return manifest if verdict.converged?
        raise Failure.new("GitHub image build for #{sha}: #{verdict.note}", detail: verdict.detail) if verdict.failed?

        reporter.warn("dry run: GitHub images for #{sha} are not ready (#{verdict.note}); not waiting")
        return nil
      end

      waiter.until(
        label: "GitHub image build for #{sha}",
        timeout: config.github_images_timeout,
        poll: config.github_images_poll_interval,
        report_every: 60
      ) { build_verdict { |found| manifest = found } }
      manifest
    end

    def build_verdict
      run = latest_run
      if run.nil?
        dispatch! unless @dispatched
        return Waiter.pending(no_run_note)
      end

      announce(run)
      return Waiter.pending("#{run["url"]} is #{run["status"].to_s.tr("_", " ")}") unless run["status"] == "completed"

      unless run["conclusion"] == "success"
        return Waiter.failed(
          "the GitHub build for #{sha} #{conclusion_phrase(run["conclusion"])}: #{run["url"]}",
          detail: "Fix the build, or re-run it: gh run rerun #{run["databaseId"]} --repo #{gh_repo} --failed\n" \
            "bin/deploy --from-github never retriggers a failed build itself; once a newer run for " \
            "#{commit} exists, the next deploy waits for that one instead."
        )
      end

      manifest = load_manifest(run)
      problem = manifest_problem(manifest)
      return Waiter.failed(problem, detail: run["url"]) if problem

      missing = images.all_registries.reject { |registry| RegistryDigest.of(shell, "#{registry}:#{sha}") }
      unless missing.empty?
        return Waiter.failed(
          "the GitHub build for #{sha} succeeded but #{missing.map { |r| "#{r}:#{sha}" }.join(", ")} " \
          "#{missing.one? ? "is" : "are"} not in the registry",
          detail: run["url"]
        )
      end

      yield manifest.merge("run_url" => run["url"])
      Waiter.converged("GitHub built every image for #{sha}")
    end

    def no_run_note
      if @dispatched
        "dispatched #{config.github_images_workflow} for #{commit}, but GitHub lists no run for it yet " \
          "-- to start one by hand: #{dispatch_command.join(" ")}"
      else
        "no #{config.github_images_workflow} run for #{commit} yet -- start one: #{dispatch_command.join(" ")}"
      end
    end

    # The workflow builds only on dispatch, so a commit nobody has asked for
    # has no run. Ask exactly once per deploy: GitHub takes a few seconds to
    # list a dispatched run, and asking again in that window would queue a
    # second build of the same commit. A dry run records the dispatch instead
    # of making it.
    def dispatch!
      @dispatched = true
      reporter.step("no GitHub build for #{commit} yet; dispatching #{config.github_images_workflow}")
      result = shell.write(dispatch_command, label: "gh")
      return if result.success?

      raise Failure.new(
        "could not dispatch #{config.github_images_workflow} for #{commit}",
        detail: [ result.stderr.to_s.strip, "gh must be logged in with permission to run workflows (actions: write)." ]
          .reject(&:empty?).join("\n")
      )
    end

    # --ref main: the workflow builds only commits on main, and refuses a run
    # dispatched from any other branch.
    def dispatch_command
      [ "gh", "workflow", "run", config.github_images_workflow, "--repo", gh_repo, "--ref", "main", "-f", "sha=#{commit}" ]
    end

    # The newest run for this commit: a re-run or a later dispatch supersedes
    # an earlier failure, and only the newest one is what GitHub now says.
    def latest_run
      result = shell.read([
        "gh", "run", "list", "--repo", gh_repo, "--workflow", config.github_images_workflow,
        "--limit", "100", "--json", "databaseId,displayTitle,status,conclusion,url,createdAt"
      ], label: "gh")
      unless result.success?
        raise Failure.new(
          "cannot list GitHub runs of #{config.github_images_workflow} -- is the workflow on main, and gh logged in?",
          detail: result.stderr
        )
      end

      runs = JSON.parse(result.out).select { |run| run["displayTitle"] == "#{RUN_TITLE_PREFIX}#{commit}" }
      runs.max_by { |run| run["createdAt"].to_s }
    rescue JSON::ParserError => e
      raise Failure.new("unreadable answer from gh run list", detail: e.message)
    end

    def announce(run)
      return if @announced_run == run["databaseId"]

      @announced_run = run["databaseId"]
      reporter.step("GitHub build: #{run["url"]}")
    end

    def conclusion_phrase(conclusion)
      case conclusion
      when "failure" then "failed"
      when "cancelled" then "was cancelled"
      when "timed_out" then "timed out"
      else "ended #{conclusion || "without a conclusion"}"
      end
    end

    def load_manifest(run)
      Dir.mktmpdir("syrus-deploy-images") do |dir|
        result = shell.read([
          "gh", "run", "download", run["databaseId"].to_s, "--repo", gh_repo, "--name", ARTIFACT, "--dir", dir
        ], label: "gh")
        path = File.join(dir, MANIFEST_FILE)
        unless result.success? && File.file?(path)
          raise Failure.new("the GitHub build for #{sha} has no #{ARTIFACT} artifact", detail: result.stderr)
        end

        JSON.parse(File.read(path))
      end
    rescue JSON::ParserError => e
      raise Failure.new("the GitHub build's #{MANIFEST_FILE} is unreadable", detail: e.message)
    end

    # The manifest must describe this commit, under this deploy's tag, for
    # exactly the image set this checkout deploys -- the same set the Flux
    # overrides and live pins are about to name.
    def manifest_problem(manifest)
      return "the GitHub build's manifest has schema #{manifest["schema"].inspect}, expected #{MANIFEST_SCHEMA}" unless manifest["schema"] == MANIFEST_SCHEMA
      return "the GitHub build's manifest is for commit #{manifest["commit"]}, not #{commit}" unless manifest["commit"] == commit
      return "the GitHub build tagged #{manifest["tag"]}, but this deploy pins #{sha}" unless manifest["tag"] == sha
      return "the GitHub build is for #{manifest["platform"]}, not #{PLATFORM}" unless manifest["platform"] == PLATFORM

      built = manifest.fetch("images", {}).keys.sort
      expected = images.all_registries.sort
      return nil if built == expected

      "the GitHub build's image set differs from this deploy's " \
        "(missing: #{(expected - built).join(", ").then { |s| s.empty? ? "none" : s }}; " \
        "extra: #{(built - expected).join(", ").then { |s| s.empty? ? "none" : s }}) -- " \
        "deploy from a checkout of #{sha}"
    end

    def verify_digests!(manifest)
      mismatches = images.all_registries.filter_map do |registry|
        expected = manifest.dig("images", registry, "digest")
        live = RegistryDigest.of(shell, "#{registry}:#{sha}")
        next if live && live == expected

        "#{registry}:#{sha} resolves to #{live || "nothing"}, GitHub built #{expected}"
      end
      unless mismatches.empty?
        raise Failure.new("the registry does not hold the images GitHub built for #{sha}", detail: mismatches.join("\n"))
      end

      reporter.ok("#{images.all_registries.size} image digests for #{sha} match GitHub's build")
    end

    def move_channel_tag!(manifest)
      tag = Images::CHANNEL_TAG
      images.all_registries.each do |registry|
        digest = manifest.dig("images", registry, "digest")
        reporter.step("#{registry}:#{tag} → #{sha} (#{digest})")
        result = shell.stream_write([
          "docker", "buildx", "imagetools", "create", "--tag", "#{registry}:#{tag}", "#{registry}@#{digest}"
        ])
        raise Failure.new("#{registry}:#{tag} could not be moved to #{sha}") unless result.success?
      end
    end
  end
end
