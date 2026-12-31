require "fileutils"
require "digest"
require "json"
require "rbconfig"
require "securerandom"

class ImmutableSourceCheckout
  include WorkspaceGitTransportPreference

  # Relative to WorkflowWorkspace.scratch_path_for, which is beside the
  # workflow workspace rather than inside it -- see the note there for what
  # putting this scratch under the workspace cost.
  CHECKOUT_ROOT = "immutable-checkouts/steps".freeze
  PREPARE_CACHE_ROOT = "immutable-checkouts/prepare-cache".freeze
  PREPARE_CACHE_LOCK_ROOT = "immutable-checkouts/prepare-cache-locks".freeze
  ARCHIVE_STAGING_ROOT = "immutable-checkouts/archives".freeze
  NAMESPACE_OVERLAY_FALLBACK_REASON = "user-namespace overlay is invisible to host-side checkout verification".freeze
  PREPARED_MARKER = ".syrus/immutable-source-prepared.json".freeze
  PREPARED_ARCHIVE_CONTENT_TYPE = PreparedWorkspaceArchive::CONTENT_TYPE
  PREPARED_ARCHIVE_MAX_BYTES = PreparedWorkspaceArchive::MAX_BYTES
  # A grader fan-out materializes ~20 checkouts at once. When the hosting
  # fetch is the only source, GitHub resets some of those concurrent HTTP/2
  # streams; one reset used to fail the grader -- and, through grader_collect,
  # the whole workflow -- as infrastructure. Retry connection-level failures
  # in place, a few times, with jitter so the retries do not stampede again.
  HOSTING_FETCH_ATTEMPTS = 4
  HOSTING_FETCH_BACKOFF = [ 2, 5, 10 ].freeze
  MIRROR_SEED_REF_PREFIX = "refs/syrus/mirror-seed/".freeze

  attr_reader :path

  class << self
    # Test seam: specs replace the wait between hosting fetch attempts.
    attr_writer :retry_sleeper

    def retry_sleeper = @retry_sleeper || ->(seconds) { sleep(seconds) }
  end

  def self.path_for(step)
    WorkflowWorkspace.scratch_path_for(step.workflow).join(CHECKOUT_ROOT, step.id.to_s)
  end

  def initialize(step, git: nil, log: nil, run: nil)
    @step = step
    @workflow = step.workflow
    @job = @workflow.job
    @repository = @job.repository
    @git = git || GitRunner.new(workflow: @workflow)
    @log = log
    @run = run
    @path = self.class.path_for(step)
    @env = { "GIT_TERMINAL_PROMPT" => "0" }
  end

  def setup
    @setup_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    raise_infrastructure!("immutable source checkout is disabled for #{@repository.slug}") unless enabled_for_step?

    snapshot = source_snapshot
    log("[immutable_source_checkout] verifying source snapshot ##{snapshot.id} #{snapshot.source_ref}@#{snapshot.source_sha.first(7)}")
    restored_from_prepare_cache = false
    restored_from_archive = false
    unless valid_checkout?(snapshot)
      restored_from_prepare_cache = restore_prepare_cache_checkout!(snapshot)
      restored_from_archive = restore_prepared_archive_checkout!(snapshot) unless restored_from_prepare_cache
      materialize!(snapshot) unless restored_from_prepare_cache || restored_from_archive || valid_checkout?(snapshot)
    end
    verify_head!(snapshot)
    # Both restore paths already fetched the base ref, pruned stale refs and
    # wrote the exclude entries into this exact checkout, and nothing has
    # touched it since. Doing it again cost every grader a second hosting
    # fetch of the base branch (5-13 seconds in production) for a ref that
    # had just been verified against the same expected SHA.
    unless restored_from_prepare_cache || restored_from_archive
      ensure_base_ref!
      ensure_exclude_entry
    end
    prepare_cache = build_prepare_cache(snapshot)
    record_prepare_fingerprint!(snapshot, prepare_cache)
    if @relocated_install_artifacts.present?
      rebuild_relocated_install_artifacts!(snapshot, prepare_cache)
    elsif restored_from_prepare_cache && prepare_cache.hit?
      record_prepare_cache!(prepare_cache, "hit")
      log("[immutable_source_checkout] prepare cache hit: #{prepare_cache.short_cache_key}")
    elsif restored_from_archive && prepared_archive_matches_prepare_cache?(snapshot, prepare_cache)
      finalize_restored_prepared_archive!(snapshot, prepare_cache)
    else
      rematerialize_restored_checkout!(snapshot) if restored_from_prepare_cache || restored_from_archive
      prepare_with_cache!(snapshot, prepare_cache)
    end
    refresh_target_fingerprints!
    record_checkout_details!(snapshot)
    record_run_source_snapshot!(snapshot)
  end

  # Rebuild this step's own workspace from the prepared layer it came from.
  #
  # A materialized workspace has been observed short of its source: three
  # concurrent graders on one host produced trees missing the last four entries
  # in the layer's readdir order, 48 seconds after that layer was complete and
  # unmodified, while a fourth grader materialized the full tree from the same
  # layer two minutes later. The mechanism is not yet explained -- the link tree
  # handles symlinks explicitly and discards the whole destination on any
  # SystemCallError, so it should not be able to emit a partial tree at all.
  #
  # What *is* established is that the layer was intact and only the private copy
  # was short, so the recovery is to rebuild that copy and nothing else. The
  # layer is deliberately left alone: every grader on the host links against it,
  # and rebuilding or deleting it to repair one grader's workspace would pull the
  # tree out from under the others.
  def rematerialize_step_workspace!(reason:)
    snapshot = source_snapshot
    layer = prepared_layer_for(snapshot)
    return false unless layer

    log("[immutable_source_checkout] re-materializing step workspace from #{layer.basename}: #{reason}")
    FileUtils.rm_rf(path.to_s)
    FileUtils.mkdir_p(path)
    copy_tree!(layer, path)
    verify_head!(snapshot)
    ensure_base_ref!
    ensure_exclude_entry
    true
  rescue StandardError => e
    log("[immutable_source_checkout] step workspace re-materialization failed: #{e.class}: #{e.message}")
    false
  end

  # True when this step's checkout is an overlay that exists only inside a
  # user namespace: the host path is an empty directory, so code that inspects
  # the tree directly (rather than through a command) must not conclude
  # anything from it.
  def namespace_overlay?
    ImmutableSourceCheckoutOverlay::NamespaceMount.for(path).present?
  end

  # Frees the per-step overlay state (upperdir, workdir, namespace marker)
  # once the step no longer needs the tree. The host-side mount directory and
  # the grade logs written into it are kept. Safe to call repeatedly.
  def release_step_state!
    ImmutableSourceCheckoutOverlay.release_namespace_state!(path, log: ->(message) { log(message) })
  end

  def branch_name
    source_snapshot.source_ref.to_s.delete_prefix("refs/heads/").presence || "HEAD"
  end

  def base_ref
    WorkflowWorkspace.base_ref_for(@job, workflow: @workflow)
  end

  private

  def enabled_for_step?
    @step.placement_policy == Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT &&
      Feature.distributed_workflow_dag_enabled?(@repository)
  end

  def source_snapshot
    snapshot_id = @step.details.to_h["source_snapshot_id"]
    raise_infrastructure!("workflow source snapshot metadata missing: source_snapshot_id") if snapshot_id.blank?

    @workflow.source_snapshots.find(snapshot_id)
  rescue ActiveRecord::RecordNotFound
    raise_infrastructure!("workflow source snapshot metadata missing: source_snapshot_id=#{snapshot_id}")
  end

  def materialize!(snapshot)
    release_step_state!
    FileUtils.rm_rf(path.to_s)
    FileUtils.mkdir_p(path.dirname)

    log("[immutable_source_checkout] materializing detached checkout at #{path}")
    @git.run("init", path.to_s)
    @git.run("remote", "add", "origin", @repository.remote_url, chdir: path.to_s)
    fetch_snapshot!(snapshot)
    @git.run("checkout", "--detach", snapshot.source_sha, chdir: path.to_s)
  rescue GitRunner::GitError => e
    raise_infrastructure!("immutable source checkout failed for #{snapshot.source_ref}@#{snapshot.source_sha}: #{e.message}")
  end

  def fetch_snapshot!(snapshot)
    log("[immutable_source_checkout] fetching #{snapshot.source_ref} for snapshot ##{snapshot.id}")
    log("[immutable_source_checkout] trying preferred workspace Git transport for #{snapshot.source_ref}")
    fetch_via_transport!(
      repository: @repository,
      user: @job.user,
      refspec: source_refspec(snapshot),
      chdir: path.to_s,
      verify_sha: snapshot.source_sha,
      env: @env,
      fetch_args: [ "--no-tags" ]
    ) do
      log("[immutable_source_checkout] preferred transport unavailable or stale; falling back to authenticated hosting fetch for #{snapshot.source_ref}")
      seed_objects_from_mirror!
      with_hosting_fetch_retries(snapshot.source_ref) do
        authenticated_git("git_immutable_source_fetch") do |url|
          @git.run("fetch", "--no-tags", url, source_refspec(snapshot), chdir: path.to_s, env: @env)
        end
      end
    end
    raise GitRunner::GitError.new([ "fetch", snapshot.source_ref ], 128, "fetched ref does not contain expected snapshot SHA #{snapshot.source_sha}") unless git_object_present?(snapshot.source_sha)

    record_origin_head!(snapshot)
    log("[immutable_source_checkout] fetched #{snapshot.source_ref} for snapshot ##{snapshot.id}")
  rescue GitRunner::GitError => e
    raise_infrastructure!("immutable source checkout missing ref #{snapshot.source_ref}: #{e.message}")
  end

  # The mirror carries branches and tags but not the snapshot refs, so a
  # snapshot fetch falls back to the hosting platform -- which, into an empty
  # repository, is a full clone per grader. Seeding the default branch from
  # the mirror first leaves the hosting fetch only the snapshot's own delta.
  # Best effort: without a mirror, or if it fails, the hosting fetch simply
  # transfers everything as before.
  def seed_objects_from_mirror!
    branch = @repository.default_branch.to_s.presence
    return unless branch

    seed_ref = "#{MIRROR_SEED_REF_PREFIX}#{branch}"
    seeded = try_mirror_transport(repository: @repository, user: @job.user, verify: -> { true }) do |url, mirror_env|
      @git.run("fetch", "--no-tags", url, "+refs/heads/#{branch}:#{seed_ref}", chdir: path.to_s, env: @env.merge(mirror_env))
    end
    return unless seeded

    # The objects are what matter; the ref would only be noise in the checkout.
    @git.run("update-ref", "-d", seed_ref, chdir: path.to_s)
    log("[immutable_source_checkout] seeded objects from the workspace Git transport (#{branch})")
  rescue GitRunner::GitError => e
    log("[immutable_source_checkout] mirror seed skipped: #{e.message}")
  end

  def with_hosting_fetch_retries(label)
    attempt = 0
    begin
      attempt += 1
      yield
    rescue GitRunner::GitError => e
      raise unless attempt < HOSTING_FETCH_ATTEMPTS && e.transient?

      delay = HOSTING_FETCH_BACKOFF.fetch(attempt - 1, HOSTING_FETCH_BACKOFF.last)
      delay += rand * delay
      log("[immutable_source_checkout] transient hosting fetch failure for #{label} (attempt #{attempt}/#{HOSTING_FETCH_ATTEMPTS}); retrying in #{delay.round(1)}s: #{e.message.lines.first.to_s.strip}")
      self.class.retry_sleeper.call(delay)
      retry
    end
  end

  def source_refspec(snapshot)
    branch = source_branch(snapshot)
    return snapshot.source_ref if branch.blank?

    "+#{snapshot.source_ref}:refs/remotes/origin/#{branch}"
  end

  def record_origin_head!(snapshot)
    branch = source_branch(snapshot)
    return if branch.blank?

    @git.run("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/#{branch}", chdir: path.to_s)
  rescue GitRunner::GitError
    nil
  end

  def source_branch(snapshot)
    snapshot.source_ref.to_s.delete_prefix("refs/heads/") if snapshot.source_ref.to_s.start_with?("refs/heads/")
  end

  def valid_checkout?(snapshot)
    return false unless path.join(".git").directory?

    @git.run("rev-parse", "HEAD", chdir: path.to_s).strip == snapshot.source_sha
  rescue GitRunner::GitError
    false
  end

  def verify_head!(snapshot)
    actual = @git.run("rev-parse", "HEAD", chdir: path.to_s).strip
    if actual == snapshot.source_sha
      log("[immutable_source_checkout] verified HEAD #{actual.first(7)} for snapshot ##{snapshot.id}")
      return
    end

    raise_infrastructure!(
      "immutable source checkout SHA mismatch: expected #{snapshot.source_sha}, got #{actual}"
    )
  rescue GitRunner::GitError => e
    raise_infrastructure!("immutable source checkout SHA mismatch: could not read HEAD: #{e.message}")
  end

  def ensure_base_ref!
    fetch_base_ref!
    prune_stale_remote_refs!
  end

  # A checkout restored from a prepare cache or a prepared archive carries
  # whatever remote-tracking refs existed when that layer was built, and only
  # the base ref is refreshed here. A grader that picks its own diff base
  # from the checkout's refs (the repository's own scripts, from any branch
  # age) would find a stale origin/main hours behind and grade migrations
  # that landed on main since as this branch's own changes. Keep exactly the
  # refs this checkout vouches for: the base, the source branch, and
  # origin/HEAD when it points at one of them.
  def prune_stale_remote_refs!
    keep = [ remote_tracking_ref(*remote_tracking_ref_parts(base_ref)) ]
    source_branch_name = source_branch(source_snapshot)
    keep << remote_tracking_ref("origin", source_branch_name) if source_branch_name.present?
    refs = @git.run("for-each-ref", "--format=%(refname) %(symref)", "refs/remotes", chdir: path.to_s).lines.map(&:split)
    stale = refs.filter_map do |name, symref_target|
      next if keep.include?(name)
      next if symref_target.present? && keep.include?(symref_target)

      name
    end
    return if stale.empty?

    # One transaction for all of them. A prepared layer carries every branch
    # its workspace ever saw -- hundreds -- and deleting them one `git
    # update-ref` (and one synchronous log line) at a time cost a production
    # grader over a minute before its command started.
    @git.run(
      "update-ref", "--no-deref", "--stdin",
      chdir: path.to_s,
      stdin_data: stale.map { |name| "delete #{name}\n" }.join
    )
    log("[immutable_source_checkout] removed #{stale.size} stale remote-tracking ref(s): #{stale.first(5).join(', ')}#{', ...' if stale.size > 5}")
  rescue GitRunner::GitError => e
    raise_infrastructure!("immutable source checkout could not prune stale remote refs: #{e.message}")
  end

  def fetch_base_ref!
    remote, branch = remote_tracking_ref_parts(base_ref)
    repository = remote_repository(remote)
    return if git_ref_exists?(base_ref) && !WorkspaceGitTransports.for(repository, user: @job.user)

    log("[immutable_source_checkout] fetching base ref #{base_ref}")
    ensure_remote!(remote)
    begin
      fetch_remote_branch!(remote, branch, destination_ref: remote_tracking_ref(remote, branch))
    rescue GitRunner::GitError => e
      raise unless missing_remote_ref?(e)

      resolve_deleted_base_ref!(remote, branch)
    end
    return if git_ref_exists?(base_ref)

    raise_infrastructure!("immutable source checkout missing base ref #{base_ref}")
  rescue GitRunner::GitError => e
    raise_infrastructure!("immutable source checkout failed to fetch base ref #{base_ref}: #{e.message}")
  end

  def git_ref_exists?(ref)
    @git.run("rev-parse", "--verify", "--quiet", ref, chdir: path.to_s)
    true
  rescue GitRunner::GitError
    false
  end

  def remote_tracking_ref_parts(ref)
    remote, branch = ref.to_s.split("/", 2)
    if remote.blank? || branch.blank?
      raise_infrastructure!("immutable source checkout cannot determine base ref #{ref}")
    end

    [ remote, branch ]
  end

  def resolve_deleted_base_ref!(remote, branch)
    repository = remote_repository(remote)
    default_branch = repository.default_branch.to_s.presence
    raise_base_ref_unavailable! unless default_branch

    log("[immutable_source_checkout] base ref #{base_ref} no longer exists; fetching #{remote}/#{default_branch} for fallback")
    begin
      fetch_remote_branch!(remote, default_branch, destination_ref: remote_tracking_ref(remote, default_branch))
    rescue GitRunner::GitError => e
      raise unless missing_remote_ref?(e)

      raise_base_ref_unavailable!
    end

    default_ref = remote_tracking_ref(remote, default_branch)
    parent_landed_sha = parent_landed_sha_for(repository)
    target = parent_landed_sha if parent_landed_sha && git_ref_exists?(parent_landed_sha)
    target ||= default_ref if git_ref_exists?(default_ref)
    raise_base_ref_unavailable! unless target

    @git.run("update-ref", remote_tracking_ref(remote, branch), target, chdir: path.to_s)
    log("[immutable_source_checkout] resolved deleted base ref #{base_ref} to #{target}")
  end

  def fetch_remote_branch!(remote, branch, destination_ref:)
    repository = remote_repository(remote)
    refspec = "+refs/heads/#{branch}:#{destination_ref}"
    expected_sha = expected_base_sha(remote, branch)
    unless expected_sha && WorkspaceGitTransports.for(repository, user: @job.user)
      return authenticated_base_fetch!(repository, refspec)
    end

    log("[immutable_source_checkout] trying preferred workspace Git transport for #{remote}/#{branch}")
    fetch_via_transport!(
      repository: repository,
      user: @job.user,
      refspec: refspec,
      chdir: path.to_s,
      verify: -> { git_ref_sha(destination_ref) == expected_sha },
      env: @env,
      fetch_args: [ "--no-tags" ]
    ) do
      log("[immutable_source_checkout] preferred transport unavailable or stale; falling back to authenticated hosting fetch for #{remote}/#{branch}")
      authenticated_base_fetch!(repository, refspec)
    end
  end

  def expected_base_sha(remote, branch)
    snapshot = source_snapshot
    return snapshot.source_sha if remote == "origin" && snapshot.source_ref == "refs/heads/#{branch}"
    return unless branch == @job.effective_base_branch

    @workflow.artifact(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY).presence ||
      @job.mergeability_base_sha.presence
  end

  def authenticated_base_fetch!(repository, refspec)
    authenticated_git_for(repository, "git_immutable_source_base_fetch") do |url|
      @git.run("fetch", "--no-tags", url, refspec, chdir: path.to_s, env: @env)
    end
  end

  def git_ref_sha(ref)
    @git.run("rev-parse", "--verify", ref, chdir: path.to_s).strip
  rescue GitRunner::GitError
    nil
  end

  def git_object_present?(revision)
    @git.run("cat-file", "-e", "#{revision}^{commit}", chdir: path.to_s)
    true
  rescue GitRunner::GitError
    false
  end

  def parent_landed_sha_for(repository)
    parent = @job.parent_job
    return unless parent&.repository_id == repository.id

    parent.landed_sha.to_s.presence
  end

  def remote_tracking_ref(remote, branch)
    "refs/remotes/#{remote}/#{branch}"
  end

  def missing_remote_ref?(error)
    error.respond_to?(:kind) && error.kind == :ref_missing
  end

  def raise_base_ref_unavailable!
    raise WorkflowSourceSnapshots::BaseRefUnavailableError,
      "immutable source checkout cannot resolve deleted base ref #{base_ref} from the parent merge commit or default branch"
  end

  def ensure_remote!(remote)
    @git.run("remote", "get-url", remote, chdir: path.to_s)
  rescue GitRunner::GitError
    @git.run("remote", "add", remote, remote_repository(remote).remote_url, chdir: path.to_s)
  end

  def authenticated_git(operation_type, &block)
    authenticated_git_for(@repository, operation_type, &block)
  end

  def authenticated_git_for(repository, operation_type, &block)
    GithubAuthenticatedGit.run(
      repository: repository,
      user: @job.user,
      git: @git,
      operation_type: operation_type,
      log: @log,
      &block
    )
  end

  def remote_repository(remote)
    remote == "upstream" ? @job.base_repository : @repository
  end

  def ensure_exclude_entry
    GitInfoExclude.ensure_entry!(path, WorkflowWorkspace::EXCLUDE_ENTRY)
    GitInfoExclude.ensure_entry!(path, WorkflowWorkspace::LOCK_SENTINEL)
  end

  def build_prepare_cache(snapshot)
    plan = RepoPrepPlan.for(path)
    PrepareCache.new(
      workflow: @workflow,
      step: @step,
      snapshot: snapshot,
      plan: plan,
      checkout_path: path,
      worker_storage_key: WorkerStorageIdentity.queue_key
    )
  end

  def prepare_with_cache!(snapshot, prepare_cache)
    prepare_cache.with_lock do
      if prepare_cache.hit?
        FileUtils.rm_rf(path.to_s)
        FileUtils.mkdir_p(path.dirname)
        copy_tree!(prepare_cache.path, path)
        verify_head!(snapshot)
        ensure_base_ref!
        ensure_exclude_entry
        record_prepare_cache!(prepare_cache, "hit")
        log("[immutable_source_checkout] prepare cache hit: #{prepare_cache.short_cache_key}")
        return
      end

      if restore_prepared_archive!(snapshot, prepare_cache)
        record_prepare_cache!(prepare_cache, "archive_hit")
        log("[immutable_source_checkout] prepare archive hit: #{prepare_cache.short_cache_key}")
        return
      end

      return if restore_from_prepare_fingerprint!(snapshot, prepare_cache)

      record_prepare_cache!(prepare_cache, "miss")
      prepare!(snapshot, prepare_cache)
    end
  end

  # Nothing on this host was prepared for this snapshot and no archive is
  # attached to it, which is where every round's first grader on a host for a
  # new snapshot ends up. It used to run the full prepare here -- `bundle
  # install`, `npm ci`, three to four minutes the round's other graders on the
  # host spend waiting on this lock -- although what that prepare builds is
  # named by the prepare fingerprint, not by the revision: in a production
  # sample, 126 of 175 full installs found on finishing that an archive with
  # the same fingerprint had already been published.
  #
  # So look for that dependency closure first: this host's prepared layer for
  # the fingerprint, or else an archive another snapshot of this repository
  # published for it. Restore it the way the archive overlay path does -- link
  # the layer, move this private checkout to the snapshot -- then record and
  # store the checkout as this snapshot's prepare cache entry, which the
  # graders waiting on the lock hit.
  def restore_from_prepare_fingerprint!(snapshot, prepare_cache)
    return false unless overlay_restore_enabled?

    plan = prepare_cache.plan
    # Nothing to reuse for an empty plan, and an invalid one must still fail
    # loudly in prepare! rather than be papered over by a restored tree.
    return false if plan.error? || plan.commands.empty?

    fingerprint = prepare_cache.prepare_fingerprint
    archive = nil
    restored = restore_checkout_from_prepared_layer(snapshot, fingerprint) do
      archive = reusable_prepared_archive(fingerprint)
    end
    return false unless restored

    if @relocated_install_artifacts.present?
      rebuild_relocated_install_artifacts!(snapshot, prepare_cache)
      return true
    end

    record_prepared!(snapshot, plan, prepare_cache)
    prepare_cache.store_from!(path)
    record_prepare_cache!(
      prepare_cache,
      "fingerprint_hit",
      reused_from: archive ? "prepared_archive" : "prepared_layer",
      bytes: archive&.blob&.byte_size
    )
    origin = archive ? "the archive published for snapshot ##{archive.blob.metadata.to_h['source_snapshot_id']}" : "this host's prepared layer"
    log("[immutable_source_checkout] prepare fingerprint hit: restored #{fingerprint.first(12)} from #{origin} instead of running prepare")
    # Other hosts' first graders find the archive attached to this snapshot.
    publish_prepared_archive!(snapshot, prepare_cache) unless snapshot.prepared_workspace_archive.attached?
    true
  end

  # Links this step's checkout from the host's prepared layer for the
  # fingerprint -- extracting the archive the block returns into the layer
  # first when the host has none -- and moves it to the snapshot. Returns
  # false with the materialized checkout untouched when there is nothing to
  # restore from, and false with a freshly materialized checkout when the
  # restore failed partway.
  def restore_checkout_from_prepared_layer(snapshot, fingerprint, &archive)
    layer_path = PreparedLayerCache.path_for(storage_key: sanitized_worker_storage_key, fingerprint: fingerprint)
    return false unless link_prepared_layer!(layer_path, archive_prefix: "fingerprint-restore", &archive)

    move_checkout_to_snapshot!(snapshot)
    verify_head!(snapshot)
    ensure_base_ref!
    ensure_exclude_entry
    detect_relocated_install_artifacts!
    verify_restored_layer_checkout! if @relocated_install_artifacts.empty?
    true
  rescue StandardError => e
    log("[immutable_source_checkout] prepared layer restore failed; falling back to local prepare: #{e.class}: #{e.message}")
    @relocated_install_artifacts = nil
    release_step_state!
    FileUtils.rm_rf(path.to_s)
    materialize!(snapshot)
    verify_head!(snapshot)
    ensure_base_ref!
    ensure_exclude_entry
    false
  end

  # A finished layer is complete, but the grader runs in this private tree,
  # so check the tree it got: every tracked file present, and -- where the
  # layer records them -- the install artifacts its lockfiles promise. (A
  # layer unpacked from an archive the mutable workspace published carries no
  # manifest; this step's record_prepared! writes one.)
  def verify_restored_layer_checkout!
    missing = @git.run("ls-files", "--deleted", chdir: path.to_s).lines.map(&:strip).reject(&:empty?)
    raise "restored checkout is missing tracked files: #{missing.first(3).join(', ')}" if missing.any?
    return unless prepared_marker.file?
    return if InstallArtifactManifest.from_marker(path).matches?

    raise "restored prepared layer artifacts failed validation"
  end

  def prepare!(snapshot, prepare_cache)
    plan = prepare_cache.plan
    log("[immutable_source_checkout] prepare source: #{plan.source}")
    log("[immutable_source_checkout] prepare note: #{plan.note}") if plan.note
    fail_on_prepare_plan_error!(plan) if plan.error?

    if plan.commands.empty?
      record_prepared!(snapshot, plan, prepare_cache)
      prepare_cache.store_from!(path)
      return
    end

    plan.commands.each_with_index do |command, index|
      occurrence = index + 1
      log("[immutable_source_checkout] prepare (#{occurrence}/#{plan.commands.size}) $ #{command}")
      next if run_prepare_command_with_retry(command, occurrence: occurrence)

      if plan.guessed?
        log("[immutable_source_checkout] guessed prepare command failed; continuing with immutable checkout unprepared")
        return
      end

      raise_prepare_failure!(command)
    end

    record_prepared!(snapshot, plan, prepare_cache)
    prepare_cache.store_from!(path)
    publish_prepared_archive!(snapshot, prepare_cache)
  end

  # Some install outputs are valid only at the path where they were created.
  # In particular, uv's console scripts carry absolute shebangs into `.venv`.
  # Rebuild those artifacts in this grader's private checkout, while retaining
  # the relocatable files materialized from the shared layer. The rebuilt tree
  # is deliberately not published: doing so would replace one path-bound
  # shared layer with another and could mutate hard-linked files used by peers.
  def rebuild_relocated_install_artifacts!(snapshot, prepare_cache)
    paths = @relocated_install_artifacts
    log("[immutable_source_checkout] rebuilding relocated install artifacts locally: #{paths.join(', ')}")
    ImmutableSourceCheckoutLinkTree.privatize!(path, log: ->(message) { log(message) })
    paths.each { |relative| FileUtils.rm_rf(path.join(relative).to_s) }

    plan = prepare_cache.plan
    fail_on_prepare_plan_error!(plan) if plan.error?
    plan.commands.each_with_index do |command, index|
      next if run_prepare_command_with_retry(command, occurrence: index + 1)

      raise_prepare_failure!(command)
    end
    record_prepared!(snapshot, plan, prepare_cache)
    record_prepare_cache!(prepare_cache, "relocation_rebuild")
  end

  def fail_on_prepare_plan_error!(plan)
    message = "invalid prepare configuration in #{plan.source} at #{path}: #{plan.error}"
    log("[immutable_source_checkout] prepare failure: #{message}")
    raise Steps::Base::StepFailed.new(message, problem_code: :validation_or_user_error,
                                               evidence: { configuration_error: true, source: plan.source })
  end

  # The same declaration Steps::Prepare makes, from the final attempt's exit
  # status, direct probes and output tail: a registry blip is retryable, a
  # native extension that will not build is not, and neither is left for the
  # run classifier to guess from the grader's logs. The message stays as it was.
  def raise_prepare_failure!(command)
    message = "immutable source prepare command failed: #{command}"
    @last_prepare_failure = PrepareNetworkProbe.attach(@last_prepare_failure) if @last_prepare_failure
    problem = @last_prepare_failure && FailureProblems::Prepare.for(
      @last_prepare_failure,
      missing_tool: ToolProbe.missing_for(
        @last_prepare_failure, env: prepare_env, mounts: ProcessRunner.mounts(path),
        run: Thread.current[:syrus_current_run] || @step.latest_run, workflow: @workflow
      )
    )
    raise Steps::Base::StepFailed, message unless problem

    raise Steps::Base::StepFailed.new(message, problem_code: problem.code, evidence: problem.evidence)
  end

  def record_prepared!(snapshot, plan, prepare_cache)
    FileUtils.mkdir_p(prepared_marker.dirname)
    # Later checkouts reuse this tree from another directory.
    PythonVenvRelocator.relocate!(path)
    prepared_marker.write(JSON.pretty_generate(
      "source_snapshot_id" => snapshot.id,
      "workflow_id" => @workflow.id,
      "source_sha" => snapshot.source_sha,
      "source_ref" => snapshot.source_ref,
      "worker_storage_key" => prepare_cache.worker_storage_key,
      "prepare_cache_format_version" => PreparedWorkspaceArchive::PREPARE_CACHE_FORMAT_VERSION,
      "prepare_fingerprint" => prepare_cache.prepare_fingerprint,
      "worker_environment" => WorkerCapabilities.environment_fingerprint_metadata,
      "prepare_cache_key" => prepare_cache.cache_key,
      "prepared_at" => Time.current.iso8601,
      "prepare_source" => plan.source,
      "install_artifacts" => InstallArtifactManifest.capture(path)
    ))
  end

  def prepared_marker
    path.join(PREPARED_MARKER)
  end

  # Same policy as Steps::Prepare: install commands are idempotent, and a
  # failure is often registry or network noise (an `npm ci` ECONNRESET), so a
  # failed command gets one more attempt before it fails a required grader.
  # A timeout or a stop is not retried -- a second attempt would only spend
  # the full timeout again, or override whoever stopped it.
  def run_prepare_command_with_retry(command, occurrence:)
    outcome = run_prepare_command(command, occurrence: occurrence)
    return true if outcome == :ok
    return false unless outcome == :failed

    log("[immutable_source_checkout] prepare command failed; retrying once " \
        "(setup commands are idempotent, and install failures are often network noise)")
    run_prepare_command(command, occurrence: occurrence, attempt: 2) == :ok
  end

  def run_prepare_command(command, occurrence:, attempt: 1)
    current_run = Thread.current[:syrus_current_run] || @step.latest_run
    span_plan = GraderCommandSpans::Plan.for(command)
    span_recorder = GraderCommandSpans::Recorder.new(
      run: current_run,
      step: @step,
      workflow: @workflow,
      plan: span_plan,
      idempotency_scope: "prepare:#{@step.id}:#{occurrence}#{":#{attempt}" if attempt > 1}:#{Digest::SHA256.hexdigest(command)}"
    ) if current_run
    runner_command = span_recorder ? span_recorder.wrap(span_plan.shell_command) : command
    tail = +""

    result = ProcessRunner.new(
      env: prepare_env,
      command: [ "bash", "-c", runner_command ],
      mounts: ProcessRunner.mounts(path),
      network: "prepare",
      timeout: Steps::Prepare::PER_COMMAND_TIMEOUT,
      kind: "prepare",
      run: current_run,
      workflow: @workflow,
      display_command: command,
      on_spawned_process: ->(process) { span_recorder.spawned_process = process if span_recorder },
      on_output_chunk: ->(chunk) {
        visible_chunk = span_recorder ? span_recorder.consume(chunk) : chunk
        log(visible_chunk.to_s.chomp) if visible_chunk.present?
        append_prepare_output_tail(tail, visible_chunk)
      }
    ).run
    trailing_chunk = span_recorder&.flush_visible
    log(trailing_chunk.to_s.chomp) if trailing_chunk.present?
    span_recorder&.finalize!(
      exit_code: result.exit_status,
      timed_out: result.timed_out,
      stopped: result.stopped,
      operator_killed: result.operator_killed
    )

    append_prepare_output_tail(tail, trailing_chunk)
    outcome = if result.timed_out?
      :timed_out
    elsif result.stopped || result.operator_killed
      :stopped
    else
      result.success? ? :ok : :failed
    end
    @last_prepare_failure = prepare_failure_payload(command, result, tail) unless outcome == :ok
    outcome
  rescue StandardError
    span_recorder&.finalize!(exit_code: nil, timed_out: false)
    raise
  end

  def append_prepare_output_tail(tail, chunk)
    return if chunk.blank?

    limit = Steps::Prepare::OUTPUT_TAIL_BYTES
    ProcessOutput.append_tail(tail, chunk, limit)
  end

  def prepare_failure_payload(command, result, tail)
    {
      "command" => command,
      "exit_status" => result.exit_status,
      "timed_out" => result.timed_out?,
      "stopped" => result.stopped?,
      "operator_killed" => result.operator_killed?,
      "aliveness_failed" => result.aliveness_failed?,
      "duration_s" => result.duration_s&.round(2),
      "output_tail" => ProcessOutput.utf8(tail)
    }
  end

  def prepare_env
    ProcessRunner.forwarded_env(
      Steps::Prepare.prep_env_forward,
      extra: WorkspaceDependencyEnv.for(path).merge(
        Steps::Prepare.prep_extra_env(scope: PrepareScope.for_workflow(@workflow), workspace_path: path)
      )
    )
  end

  def log(message)
    @log&.call(message, kind: "system")
  end

  def raise_infrastructure!(message)
    raise WorkflowSourceSnapshots::InfrastructureStateError, message
  end

  def restore_prepared_archive!(snapshot, prepare_cache)
    attachment = snapshot.prepared_workspace_archive
    return false unless attachment.attached?
    return false unless prepared_archive_metadata_matches?(attachment.blob.metadata, snapshot, prepare_cache)

    archive_path = temporary_archive_path("restore")
    WorkerIoGate.synchronize do
      File.open(archive_path, "wb") do |file|
        attachment.download { |chunk| file.write(chunk) }
      end

      FileUtils.rm_rf(path.to_s)
      FileUtils.mkdir_p(path)
      run_tar!("tar", "-xzf", archive_path.to_s, "-C", path.to_s)
    end
    verify_head!(snapshot)
    ensure_base_ref!
    ensure_exclude_entry
    detect_relocated_install_artifacts!
    return true if @relocated_install_artifacts.present?

    record_prepared!(snapshot, prepare_cache.plan, prepare_cache)
    prepare_cache.store_from!(path)
    true
  rescue StandardError => e
    log("[immutable_source_checkout] prepared archive restore failed; falling back to local prepare: #{e.class}: #{e.message}")
    FileUtils.rm_rf(path.to_s)
    materialize!(snapshot)
    verify_head!(snapshot)
    ensure_base_ref!
    ensure_exclude_entry
    false
  ensure
    FileUtils.rm_f(archive_path.to_s) if archive_path
  end

  def prepare_cache_parent(snapshot)
    WorkflowWorkspace.scratch_path_for(@workflow).join(
      PREPARE_CACHE_ROOT,
      sanitized_worker_storage_key,
      @workflow.id.to_s,
      snapshot.source_sha
    )
  end

  # The prepared layer this step's workspace is materialized from, or nil when
  # no layer matches the snapshot. Read-only from here: the layer is shared by
  # every grader on this host, so nothing in this class may rebuild or delete
  # it on one grader's behalf.
  def prepared_layer_for(snapshot)
    cache_parent = prepare_cache_parent(snapshot)
    return nil unless cache_parent.directory?

    published_layer_dir(cache_parent, snapshot)
  end

  # Only layers that have actually been published.
  #
  # `PrepareCache#store_from!` builds a layer under a *dotted* temporary name,
  # `.<fingerprint>.version-<pid>-<hex>`, and installs the published name as a
  # symlink to it with a single rename once the copy is complete. That makes
  # publication atomic -- through the published name a reader sees either
  # nothing or a finished layer.
  #
  # Globbing with `File::FNM_DOTMATCH` threw that away. The flag makes `*` match
  # dotted entries, so the glob found the in-progress temporary directory too,
  # and `copy_checkout_tree!` copies a checkout that already contains the
  # readiness marker -- so the marker appears inside that directory early in the
  # copy, while most of the tree is still missing. A grader that globbed during
  # the copy linked its workspace from a half-written layer and failed
  # validation on whatever had not been copied yet. In production that was the
  # last four entries in the layer's readdir order, which is how one PR's
  # `AGENTS.md` -- the only tracked symlink in the repository, and the first
  # missing path `git ls-files` reports -- came to look like a symlink bug.
  #
  # The flag was never needed: `PREPARED_MARKER` begins with a literal `.syrus`,
  # and a literal dot in the pattern matches without it. A published layer is
  # named for its prepare fingerprint, a SHA256 hexdigest, so it never starts
  # with a dot. Dotted candidates are additionally rejected outright, so
  # restoring the flag cannot quietly reintroduce the race.
  def published_layer_marker(cache_parent, snapshot)
    Dir
      .glob(cache_parent.join("*", PREPARED_MARKER).to_s)
      .lazy
      .map { |candidate| Pathname.new(candidate) }
      .reject { |marker| marker.dirname.dirname.basename.to_s.start_with?(".") }
      .find { |marker| prepared_marker_snapshot_metadata_matches?(marker, snapshot) }
  end

  # The published name is a symlink to the version directory holding the tree.
  # Consumers need that directory itself, not the pointer: an overlay mount
  # takes it as its lower directory, and the recorded diagnostics name the
  # layer a workspace was actually built from.
  def published_layer_dir(cache_parent, snapshot)
    layer = published_layer_marker(cache_parent, snapshot)&.dirname&.dirname
    return nil unless layer
    return layer unless layer.symlink?

    # Only the pointer is resolved, not the whole path: `realpath` would also
    # rewrite symlinked ancestors (on macOS, /var -> /private/var), which makes
    # the recorded lower_path disagree with every other path this class logs.
    layer.dirname.join(File.readlink(layer.to_s))
  end

  def restore_prepare_cache_checkout!(snapshot)
    cache_parent = prepare_cache_parent(snapshot)
    return false unless cache_parent.directory?

    layer_path = published_layer_dir(cache_parent, snapshot)
    return false unless layer_path

    FileUtils.rm_rf(path.to_s)
    FileUtils.mkdir_p(path)
    copy_tree!(layer_path, path)
    verify_head!(snapshot)
    ensure_base_ref!
    ensure_exclude_entry
    manifest = InstallArtifactManifest.from_marker(path)
    @relocated_install_artifacts = manifest.relocation_rebuild_paths
    unless @relocated_install_artifacts.present? || manifest.matches?
      raise "restored prepare cache artifacts failed validation"
    end

    log("[immutable_source_checkout] restored checkout from local prepare cache before fetching source snapshot")
    true
  rescue StandardError => e
    log("[immutable_source_checkout] local prepare cache restore failed; falling back to prepared archive/source fetch: #{e.class}: #{e.message}")
    FileUtils.rm_rf(path.to_s)
    false
  end

  def restore_prepared_archive_checkout!(snapshot)
    attachment = snapshot.prepared_workspace_archive
    return false unless attachment.attached?

    if overlay_restore_enabled?
      return false unless prepared_archive_restorable_by_overlay?(attachment.blob.metadata, snapshot)

      return restore_prepared_archive_overlay_checkout!(attachment, snapshot)
    end
    return false unless prepared_archive_snapshot_metadata_matches?(attachment.blob.metadata, snapshot)

    archive_path = temporary_archive_path("checkout-restore")
    WorkerIoGate.synchronize do
      File.open(archive_path, "wb") do |file|
        attachment.download { |chunk| file.write(chunk) }
      end

      FileUtils.rm_rf(path.to_s)
      FileUtils.mkdir_p(path)
      run_tar!("tar", "-xzf", archive_path.to_s, "-C", path.to_s)
    end
    verify_head!(snapshot)
    ensure_base_ref!
    ensure_exclude_entry
    detect_relocated_install_artifacts!
    log("[immutable_source_checkout] restored checkout from prepared archive before fetching source snapshot")
    true
  rescue StandardError => e
    log("[immutable_source_checkout] prepared archive checkout restore failed; falling back to source fetch: #{e.class}: #{e.message}")
    FileUtils.rm_rf(path.to_s)
    false
  ensure
    FileUtils.rm_f(archive_path.to_s) if archive_path
  end

  def restore_prepared_archive_overlay_checkout!(attachment, snapshot)
    lower_path = prepared_archive_restore_path(snapshot, attachment.blob.metadata)
    unless link_prepared_layer!(lower_path, archive_prefix: "checkout-overlay-restore") { attachment }
      raise "prepared layer #{lower_path.basename} was built from another repository"
    end
    move_checkout_to_snapshot!(snapshot)
    verify_head!(snapshot)
    ensure_base_ref!
    ensure_exclude_entry
    detect_relocated_install_artifacts!
    log("[immutable_source_checkout] restored checkout from prepared archive overlay lower before fetching source snapshot")
    true
  rescue StandardError => e
    log("[immutable_source_checkout] prepared archive overlay checkout restore failed; falling back to source fetch: #{e.class}: #{e.message}")
    release_step_state!
    FileUtils.rm_rf(path.to_s)
    false
  end

  # Links this step's checkout from the host's prepared layer at layer_path,
  # first extracting the archive the block returns into the layer unless a
  # finished one is already there. Returns false, linking nothing, when there
  # is no finished layer and no archive to build one from -- and when the
  # finished layer was built from another repository: a prepare fingerprint
  # names a plan and its lockfiles, which a fork shares with its upstream,
  # while a layer is a whole checkout, objects, refs and origin included.
  #
  # A finished layer is only ever read here, never rebuilt or written: every
  # grader on this host links against it.
  def link_prepared_layer!(layer_path, archive_prefix:)
    archive_path = nil
    WorkerIoGate.synchronize do
      if valid_layer_at?(layer_path)
        log("[immutable_source_checkout] prepared layer cache hit: #{layer_path.basename}")
      else
        attachment = yield
        return false unless attachment

        archive_path = temporary_archive_path(archive_prefix)
        FileUtils.rm_rf(layer_path.to_s)
        FileUtils.mkdir_p(layer_path)
        File.open(archive_path, "wb") do |file|
          attachment.download { |chunk| file.write(chunk) }
        end
        run_tar!("tar", "-xzf", archive_path.to_s, "-C", layer_path.to_s)
        PreparedLayerCache.mark_ready!(layer_path)
      end
      return false unless prepared_layer_from_repository?(layer_path)

      PreparedLayerCache.record_use!(layer_path)
      PreparedLayerCache.evict_over_budget!(keep: layer_path, log: ->(message) { log(message) })

      FileUtils.rm_rf(path.to_s)
      copy_tree!(layer_path, path)
    end
    true
  ensure
    FileUtils.rm_f(archive_path.to_s) if archive_path
  end

  # Every checkout Syrus clones from the repository -- this one and the mutable
  # workflow workspace whose archives the fanout publishes -- points origin at
  # the repository's remote URL, so the layer's origin says whose checkout it
  # is. A manual rerun's clone of a retained failed workspace points origin at
  # that directory instead; its layers are not linked, and the grader prepares
  # from scratch.
  def prepared_layer_from_repository?(layer_path)
    origin = begin
      @git.run("config", "--get", "remote.origin.url", chdir: layer_path.to_s).strip
    rescue GitRunner::GitError
      nil
    end
    return true if origin == @repository.remote_url

    # The origin itself stays out of the log: a clone URL can carry a token.
    log("[immutable_source_checkout] prepared layer #{layer_path.basename} was not built from #{@repository.slug}; not linking it")
    false
  end

  def finalize_restored_prepared_archive!(snapshot, prepare_cache)
    prepare_cache.with_lock do
      unless prepare_cache.hit?
        record_prepared!(snapshot, prepare_cache.plan, prepare_cache)
        prepare_cache.store_from!(path)
      end
    end
    record_prepare_cache!(prepare_cache, "archive_hit")
    log("[immutable_source_checkout] prepare archive hit: #{prepare_cache.short_cache_key}")
  end

  def rematerialize_restored_checkout!(snapshot)
    log("[immutable_source_checkout] restored prepared state did not match current prepare key; rematerializing clean checkout")
    release_step_state!
    FileUtils.rm_rf(path.to_s)
    materialize!(snapshot)
    verify_head!(snapshot)
    ensure_base_ref!
    ensure_exclude_entry
  end

  def prepared_archive_matches_prepare_cache?(snapshot, prepare_cache)
    metadata = snapshot.prepared_workspace_archive.blob.metadata
    # The overlay restore moved the checkout to this snapshot itself, so what
    # has to hold is that the archive carries the closure this checkout's own
    # prepare would build, whichever snapshot it was published for.
    return prepared_archive_reusable_for?(metadata, prepare_cache.prepare_fingerprint) if overlay_restore_enabled?

    prepared_archive_metadata_matches?(metadata, snapshot, prepare_cache)
  end

  # The fingerprint is a property of the prepare plan and this worker's
  # capability environment, so it is known on every path through setup. It used
  # to be written only where an archive was uploaded -- and most workflows
  # restore rather than publish, so 4 of 3,286 snapshots carried one and the
  # publish dedupe could never find a reusable archive to attach. Record it
  # wherever it is resolved instead.
  def record_prepare_fingerprint!(snapshot, prepare_cache)
    fingerprint = prepare_cache.prepare_fingerprint
    return fingerprint if snapshot.prepare_fingerprint == fingerprint

    snapshot.update_columns(prepare_fingerprint: fingerprint, updated_at: Time.current)
    fingerprint
  end

  # Publishing uploaded a fresh ~526 MB archive for every revision, and what
  # is inside it is the dependency closure the prepare fingerprint names: in
  # production, 89 archives in a day against 2 distinct closures, 44.6 GB of
  # object storage holding about 1 GB of distinct content. So when a published
  # archive already carries this fingerprint, attach that blob instead of
  # uploading a second copy of it.
  #
  # The snapshot records its fingerprint either way, which is what makes the
  # lookup an indexed query rather than a scan of blob metadata.
  def publish_prepared_archive!(snapshot, prepare_cache)
    fingerprint = record_prepare_fingerprint!(snapshot, prepare_cache)

    reusable = reusable_prepared_archive(fingerprint)
    if reusable && !snapshot.prepared_workspace_archive.attached?
      if snapshot.attach_prepared_workspace_archive(reusable.blob)
        log("[immutable_source_checkout] prepared archive already published for #{fingerprint.first(12)}; reusing it instead of uploading")
      else
        log("[immutable_source_checkout] prepared archive for #{fingerprint.first(12)} was attached concurrently by another worker")
      end
      return
    end

    operation = lambda do
      PreparedWorkspaceArchive.publish!(
        workflow: @workflow,
        snapshot: snapshot,
        step: @step,
        path: path,
        plan: prepare_cache.plan,
        log: ->(message, **_kwargs) { log("[immutable_source_checkout] #{message}") }
      )
    end
    return operation.call unless @run

    RunHeartbeat.during(@run, &operation)
  end

  def prepared_archive_metadata_matches?(metadata, snapshot, prepare_cache)
    metadata = metadata.to_h
    expected = prepared_archive_metadata(snapshot, prepare_cache)
    matches = metadata.slice(
      "workflow_id",
      "source_snapshot_id",
      "source_sha",
      "prepare_fingerprint"
    ) == expected.slice(
      "workflow_id",
      "source_snapshot_id",
      "source_sha",
      "prepare_fingerprint"
    )
    log_metadata_mismatch("prepared archive", metadata, expected) unless matches
    matches
  end

  def prepared_archive_snapshot_metadata_matches?(metadata, snapshot, log_mismatch: true)
    metadata = metadata.to_h
    expected = {
      "workflow_id" => @workflow.id,
      "source_snapshot_id" => snapshot.id,
      "source_sha" => snapshot.source_sha,
      "prepare_cache_format_version" => PreparedWorkspaceArchive::PREPARE_CACHE_FORMAT_VERSION,
      "worker_environment" => WorkerCapabilities.environment_fingerprint_metadata
    }
    matches = metadata.slice(
      "workflow_id",
      "source_snapshot_id",
      "source_sha",
      "prepare_cache_format_version",
      "worker_environment"
    ) == expected
    log_metadata_mismatch("prepared archive", metadata, expected) if log_mismatch && !matches
    matches
  end

  # The overlay path moves the checkout to this snapshot after linking the
  # layer, so the revision an archive was built at does not matter to it --
  # only the dependency closure does. The publish dedupe attaches one
  # snapshot's archive to every later snapshot with the same prepare
  # fingerprint, and the blob's metadata keeps naming the snapshot that built
  # it, so demanding that the metadata name this snapshot rejected exactly the
  # archives the dedupe attached: in a production sample, 28 of 184 full
  # installs followed such a rejection.
  def prepared_archive_restorable_by_overlay?(metadata, snapshot)
    prepared_archive_snapshot_metadata_matches?(metadata, snapshot, log_mismatch: false) ||
      prepared_archive_reusable_for?(metadata, snapshot.prepare_fingerprint)
  end

  # Whether an archive can stand in for one built from `fingerprint`: the same
  # dependency closure, for this cache format and worker environment -- and
  # published by this repository. A fingerprint covers the prepare plan and
  # the lockfiles, which a fork shares with its upstream; the archive is a
  # whole checkout, objects, refs and origin included.
  def prepared_archive_reusable_for?(metadata, fingerprint, source: "prepared archive")
    metadata = metadata.to_h
    expected = {
      "prepare_fingerprint" => fingerprint,
      "prepare_cache_format_version" => PreparedWorkspaceArchive::PREPARE_CACHE_FORMAT_VERSION,
      "worker_environment" => WorkerCapabilities.environment_fingerprint_metadata
    }
    unless fingerprint.present? && metadata.slice(*expected.keys) == expected
      log_metadata_mismatch(source, metadata, expected)
      return false
    end
    return true if published_by_repository?(metadata["workflow_id"])

    log("[immutable_source_checkout] rejected #{source} hit: published by another repository")
    false
  end

  def published_by_repository?(workflow_id)
    return false if workflow_id.blank?
    return true if workflow_id.to_s == @workflow.id.to_s

    Workflow.joins(:job).where(id: workflow_id, jobs: { repository_id: @repository.id }).exists?
  end

  # An archive this repository already published for the fingerprint, from
  # any of its snapshots. The snapshot's fingerprint column is what the lookup
  # is indexed by, but the blob's own metadata says what was archived, so that
  # is checked too before anything unpacks it into a layer that every grader
  # on the host shares.
  def reusable_prepared_archive(fingerprint)
    archive = WorkflowSourceSnapshot.reusable_prepared_archive_for(fingerprint, repository: @repository)
    archive if archive && prepared_archive_reusable_for?(archive.blob.metadata, fingerprint, source: "reusable prepared archive")
  end

  def prepared_marker_snapshot_metadata_matches?(marker_path, snapshot)
    metadata = JSON.parse(marker_path.read)
    expected = {
      "worker_storage_key" => WorkerStorageIdentity.queue_key,
      "workflow_id" => @workflow.id,
      "source_sha" => snapshot.source_sha,
      "prepare_cache_format_version" => PreparedWorkspaceArchive::PREPARE_CACHE_FORMAT_VERSION,
      "worker_environment" => WorkerCapabilities.environment_fingerprint_metadata
    }
    matches = metadata.slice(
      "worker_storage_key",
      "workflow_id",
      "source_sha",
      "prepare_cache_format_version",
      "worker_environment"
    ) == expected.slice(
      "worker_storage_key",
      "workflow_id",
      "source_sha",
      "prepare_cache_format_version",
      "worker_environment"
    )
    log_metadata_mismatch("local prepare cache", metadata, expected) unless matches
    matches
  rescue Errno::ENOENT, JSON::ParserError
    false
  end

  def log_metadata_mismatch(source, metadata, expected)
    mismatched = expected.keys.select { |key| metadata[key] != expected[key] }
    return if mismatched.empty?

    log("[immutable_source_checkout] rejected #{source} hit: #{mismatched.join(', ')} mismatch")
  end

  def sanitized_worker_storage_key
    WorkerStorageIdentity.sanitize(WorkerStorageIdentity.queue_key) || "unknown-worker"
  end

  def prepared_archive_metadata(snapshot, prepare_cache)
    PreparedWorkspaceArchive.metadata(workflow: @workflow, snapshot: snapshot, plan: prepare_cache.plan, path: path)
  end

  # Host-level, not workflow-level: see PreparedLayerCache. The old path lived
  # inside this workflow's workspace and carried its id, so the tree was
  # downloaded, untarred and deleted again once per workflow even when an
  # identical one had just been built for the workflow before it.
  def prepared_archive_restore_path(_snapshot, metadata)
    fingerprint = metadata.to_h["prepare_fingerprint"].presence || "unknown-fingerprint"
    PreparedLayerCache.path_for(storage_key: sanitized_worker_storage_key, fingerprint: fingerprint)
  end

  def temporary_archive_path(prefix)
    WorkflowWorkspace.scratch_path_for(@workflow).join(
      ARCHIVE_STAGING_ROOT,
      "#{prefix}-#{@step.id}-#{Process.pid}-#{SecureRandom.hex(6)}.tar.gz"
    ).tap { |archive_path| FileUtils.mkdir_p(archive_path.dirname) }
  end

  def run_tar!(*args)
    capture = ProcessRunner.new(
      env: {}, command: args, mounts: ProcessRunner.mounts(WorkflowWorkspace.data_root),
      network: "grader", timeout: 10.minutes, kind: "archive",
      run: @run, workflow: @workflow, job: @job
    ).capture
    raise "tar failed: #{capture.stderr.presence || capture.result.exit_status}" unless capture.success?
  end

  def copy_tree!(source, destination)
    materialization_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    materialization_details = {
      "strategy" => "copy",
      "fallback_reason" => overlay_restore_enabled? ? "overlay disabled after support check failed" : "grader_fanout_overlay feature disabled",
      "lower_path" => source.to_s,
      "mount_path" => destination.to_s
    }

    if overlay_restore_enabled? && ImmutableSourceCheckoutOverlay.capability.user_namespace?
      # A namespace-only overlay exists only for wrapped commands; the host
      # path stays empty. This checkout verifies HEAD and compiles the target
      # graph on the host, so it needs a tree the host can read.
      materialization_details["fallback_reason"] = NAMESPACE_OVERLAY_FALLBACK_REASON
      materialization_details["overlay_capability"] = "user_namespace"
    elsif overlay_restore_enabled?
      overlay = ImmutableSourceCheckoutOverlay.mount(
        lower_path: source,
        mount_path: destination,
        log: ->(message) { log(message) }
      )
      if overlay.mounted
        record_workspace_materialization!(overlay, started_at: materialization_started_at)
        return
      end

      # Deliberately not recorded yet: the Result's own strategy for an
      # unmounted overlay is "copy", and recording it here claimed a byte copy
      # before the fallback had chosen one. One record per materialization,
      # naming what actually happened.
      materialization_details["fallback_reason"] = overlay.reason
      capability = ImmutableSourceCheckoutOverlay.capability
      materialization_details["overlay_capability"] = capability.strategy.to_s
      materialization_details["overlay_diagnostics"] = capability.diagnostics
    end

    # Hard links before a copy: the tree is ~69,000 entries and copying it
    # in-process took minutes per grader, which is most of what a graded
    # landing attempt spends its time on. Links are byte-identical by
    # definition and fall back to the copy below if the filesystem refuses
    # them.
    linked = ImmutableSourceCheckoutLinkTree.link(
      source: source,
      destination: destination,
      log: ->(message) { log(message) }
    )
    if linked.linked?
      record_workspace_materialization!(
        materialization_details.merge(
          "strategy" => linked.strategy,
          "unshared_paths" => linked.unshared_paths
        ),
        started_at: materialization_started_at
      )
      return
    end

    materialization_details["link_fallback_reason"] = linked.reason

    FileUtils.mkdir_p(destination)
    FileUtils.cp_r(
      source.children.map(&:to_s),
      destination.to_s,
      preserve: true,
      dereference_root: false
    )
    record_workspace_materialization!(materialization_details, started_at: materialization_started_at)
  end

  # A cached layer carries the dependency closure for a prepare fingerprint;
  # the revision its source sits at is whichever one happened to build it. So
  # validity here is "a checkout with prepared artifacts", not "a checkout at
  # the revision I want" -- demanding the latter is what made every revision
  # download its own 526 MB archive even though one layer serves them all.
  def valid_layer_at?(layer_path)
    layer_path = Pathname.new(layer_path)
    return false unless PreparedLayerCache.ready?(layer_path)
    return false unless layer_path.join(".git").directory?

    @git.run("rev-parse", "HEAD", chdir: layer_path.to_s)
    true
  rescue GitRunner::GitError
    false
  end

  # Moves the materialized checkout -- never the shared layer -- to the
  # revision this step actually wants. The objects it is missing come from the
  # same fetch the from-scratch path uses, which the git mirror answers over
  # the LAN.
  def move_checkout_to_snapshot!(snapshot)
    return if valid_checkout_at?(path, snapshot)

    log("[immutable_source_checkout] prepared layer sits at another revision; moving the checkout to #{snapshot.source_sha.first(9)}")
    fetch_snapshot!(snapshot)
    @git.run("checkout", "--detach", snapshot.source_sha, chdir: path.to_s)
  rescue GitRunner::GitError => e
    raise_infrastructure!("could not move the prepared layer to #{snapshot.source_sha}: #{e.message}")
  end

  def valid_checkout_at?(checkout_path, snapshot)
    checkout_path = Pathname.new(checkout_path)
    return false unless checkout_path.join(".git").directory?

    @git.run("rev-parse", "HEAD", chdir: checkout_path.to_s).strip == snapshot.source_sha
  rescue GitRunner::GitError
    false
  end

  def overlay_restore_enabled?
    @step.kind.in?(%w[grader preflight_grader]) && Feature.grader_fanout_overlay_enabled?
  end

  def record_workspace_materialization!(result, started_at:)
    details = if result.is_a?(ImmutableSourceCheckoutOverlay::Result)
      result.to_h.stringify_keys.except("mode").merge("strategy" => result.strategy).tap do |payload|
        payload["overlay_mode"] = result.mode.to_s if result.mounted?
        payload["fallback_reason"] = result.reason if result.reason.present?
      end
    else
      result.to_h.stringify_keys
    end
    @step.update!(details: @step.details.to_h.merge("immutable_source_workspace" => details.compact))
    record_run_workspace_materialization!(details)
    current_run = @run || Thread.current[:syrus_current_run] || @step.latest_run
    WorkspaceReuseOutcomes::Recorder.record(
      run: current_run,
      kind: "grader_fanout",
      outcome: details.fetch("strategy")
    ) do
      {
        prepare_fingerprint: @step.details.to_h.dig("prepare_cache", "prepare_fingerprint") ||
          PreparedWorkspaceArchive.prepare_fingerprint_for(RepoPrepPlan.for(path), path: path),
        storage_key: details["lower_path"],
        materialization_method: details.fetch("strategy"),
        fallback_reason: details["fallback_reason"] || details["link_fallback_reason"],
        grader_count: @step.details.to_h["fanout_grader_count"],
        duration_seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
      }
    end
  end

  def record_run_workspace_materialization!(details)
    current_run = @run || Thread.current[:syrus_current_run] || @step.latest_run
    return unless current_run

    payload = details.compact.slice(
      "strategy",
      "overlay_mode",
      "fallback_reason",
      "lower_path",
      "upper_path",
      "work_path",
      "mount_path"
    )
    JobLog.append!(
      run: current_run,
      kind: "system",
      chunk: "[immutable_source_workspace] #{JSON.generate(payload)}\n"
    )
  end

  # `reused_from` says where a fingerprint hit came from (this host's
  # prepared layer, or an archive another snapshot published); `bytes` is
  # what that hit downloaded.
  def record_prepare_cache!(prepare_cache, status, reused_from: nil, bytes: nil)
    details = prepare_cache.details(status)
    details["relocated_artifacts"] = @relocated_install_artifacts if status == "relocation_rebuild"
    details["reused_from"] = reused_from if reused_from
    @step.update!(details: @step.details.to_h.merge(
      "prepare_cache" => details
    ))
    return if @prepare_outcome_recorded

    @prepare_outcome_recorded = true
    current_run = @run || Thread.current[:syrus_current_run] || @step.latest_run
    WorkspaceReuseOutcomes::Recorder.record(
      run: current_run,
      kind: "prepare",
      outcome: case status
               when "miss" then "rebuilt"
               when "relocation_rebuild" then "relocation_rebuild"
               else "reused_from_archive"
               end
    ) do
      archive = prepare_cache.snapshot.prepared_workspace_archive
      {
        prepare_fingerprint: prepare_cache.prepare_fingerprint,
        storage_key: prepare_cache.cache_key,
        bytes: bytes || (status == "archive_hit" && archive.attached? ? archive.blob.byte_size : nil),
        duration_seconds: @setup_started_at && Process.clock_gettime(Process::CLOCK_MONOTONIC) - @setup_started_at
      }
    end
  end

  def detect_relocated_install_artifacts!
    @relocated_install_artifacts = InstallArtifactManifest.from_marker(path).relocation_rebuild_paths
  end

  def record_checkout_details!(snapshot)
    prepare_cache_details = @step.details.to_h["prepare_cache"].to_h
    @step.update!(details: @step.details.to_h.merge(
      "immutable_source_checkout" => {
        "worker_hostname" => SyrusVersion.hostname,
        "worker_storage_key" => WorkerStorageIdentity.queue_key,
        "source_snapshot_id" => snapshot.id,
        "source_snapshot_sha" => snapshot.source_sha,
        "source_snapshot_ref" => snapshot.source_ref,
        "prepare_cache_status" => prepare_cache_details["status"],
        "checkout_path" => path.to_s,
        "recorded_at" => Time.current.iso8601
      }.compact
    ))
  end

  def record_run_source_snapshot!(snapshot)
    current_run = Thread.current[:syrus_current_run] || @step.latest_run
    return unless current_run

    current_run.update_columns(
      head_sha: snapshot.source_sha,
      updated_at: Time.current
    )
  end

  def refresh_target_fingerprints!
    target_label = @step.details.to_h["target_label"].presence || @step.details.to_h["projected_target_label"].presence
    return if target_label.blank?

    graph = TargetGraph::Compiler.compile(path)
    fingerprints = TargetGraph::Fingerprints.for_target(
      workspace_path: path,
      graph: graph,
      label: TargetGraph::Label.parse(target_label)
    )
    @step.update!(details: @step.details.to_h.merge(
      "target_fingerprints" => fingerprints.to_h,
      "projected_target_fingerprint" => fingerprints.command_fingerprint
    ))
  rescue TargetGraph::Error, TargetGraph::Label::ParseError => e
    raise_infrastructure!("target fingerprint refresh failed for #{target_label}: #{e.message}")
  end

  class PrepareCache
    attr_reader :workflow, :step, :snapshot, :plan, :checkout_path, :worker_storage_key, :prepare_fingerprint

    def initialize(workflow:, step:, snapshot:, plan:, checkout_path:, worker_storage_key:)
      @workflow = workflow
      @step = step
      @snapshot = snapshot
      @plan = plan
      @checkout_path = checkout_path
      @worker_storage_key = worker_storage_key
      @prepare_fingerprint = fingerprint_for(plan)
    end

    def with_lock
      FileUtils.mkdir_p(lock_path.dirname)
      File.open(lock_path, File::CREAT | File::RDWR) do |lock_file|
        lock_file.flock(File::LOCK_EX)
        yield
      ensure
        lock_file&.flock(File::LOCK_UN)
      end
    end

    def hit?
      marker_path.file? && marker_matches? && artifacts_match?(path) && tracked_tree_complete?(path)
    end

    def store_from!(checkout_path)
      version_path = path.dirname.join(".#{path.basename}.version-#{Process.pid}-#{SecureRandom.hex(6)}")
      temporary_link = path.dirname.join(".#{path.basename}.link-#{Process.pid}-#{SecureRandom.hex(6)}")
      retired_path = nil
      FileUtils.rm_rf(version_path.to_s)
      FileUtils.rm_f(temporary_link.to_s)
      FileUtils.mkdir_p(path.dirname)
      FileUtils.mkdir_p(version_path)
      copy_checkout_tree!(checkout_path, version_path)
      File.symlink(version_path.basename.to_s, temporary_link.to_s)

      if path.symlink? || !path.exist?
        File.rename(temporary_link.to_s, path.to_s)
        temporary_link = nil
      else
        retired_path = path.dirname.join(".#{path.basename}.retired-#{Process.pid}-#{SecureRandom.hex(6)}")
        atomic_exchange!(temporary_link, path)
        File.rename(temporary_link.to_s, retired_path.to_s)
        temporary_link = nil
      end
    ensure
      FileUtils.rm_f(temporary_link.to_s) if temporary_link
      FileUtils.rm_rf(version_path.to_s) if version_path && !path_points_to?(version_path)
    end

    def path
      WorkflowWorkspace.scratch_path_for(workflow).join(
        PREPARE_CACHE_ROOT,
        sanitized_worker_storage_key,
        workflow.id.to_s,
        snapshot.source_sha,
        prepare_fingerprint
      )
    end

    def marker_path
      path.join(PREPARED_MARKER)
    end

    def cache_key
      [
        worker_storage_key,
        workflow.id,
        snapshot.source_sha,
        prepare_fingerprint
      ].join(":")
    end

    def short_cache_key
      Digest::SHA256.hexdigest(cache_key).first(12)
    end

    def details(status)
      {
        "status" => status,
        "worker_storage_key" => worker_storage_key,
        "workflow_id" => workflow.id,
        "source_snapshot_id" => snapshot.id,
        "source_snapshot_sha" => snapshot.source_sha,
        "prepare_fingerprint" => prepare_fingerprint,
        "worker_environment" => WorkerCapabilities.environment_fingerprint_metadata,
        "cache_key" => cache_key,
        "cache_path" => path.to_s,
        "prepare_source" => plan.source,
        "command_count" => plan.commands.size,
        "#{status}_at" => Time.current.iso8601
      }
    end

    private

    def copy_checkout_tree!(checkout_path, destination)
      attempts = 0

      begin
        FileUtils.cp_r(
          Pathname.new(checkout_path).children.map(&:to_s),
          destination.to_s,
          preserve: true,
          dereference_root: false
        )
      rescue Errno::ENOENT
        attempts += 1
        raise if attempts >= 3

        FileUtils.rm_rf(destination.to_s)
        FileUtils.mkdir_p(destination)
        retry
      end
    end

    def path_points_to?(version_path)
      path.symlink? && path.realpath == version_path.realpath
    rescue Errno::ENOENT
      false
    end

    RENAME_EXCHANGE = 2
    RENAMEAT2_SYSCALLS = {
      "x86_64" => 316,
      "aarch64" => 276,
      "arm64" => 276
    }.freeze

    def atomic_exchange!(first_path, second_path)
      syscall = renameat2_syscall
      raise "atomic prepare cache exchange is unsupported on this platform" unless syscall

      Kernel.syscall(syscall, -100, first_path.to_s, -100, second_path.to_s, RENAME_EXCHANGE)
    rescue SystemCallError, NotImplementedError => e
      raise "atomic prepare cache exchange failed: #{e.class}: #{e.message}"
    end

    # renameat2 is a Linux syscall and its number varies by CPU, so the CPU
    # table says which number to use, not whether the host has the call. macOS
    # on arm64 matched the table and then raised NotImplementedError out of
    # Kernel.syscall -- neither the clear "unsupported platform" error this is
    # meant to raise nor anything a caller can act on. Workers run Linux, so
    # this only ever bit a developer machine, which is exactly where an
    # unhelpful error costs the most time.
    def renameat2_syscall
      return nil unless RbConfig::CONFIG["host_os"].to_s.include?("linux")

      RENAMEAT2_SYSCALLS[RbConfig::CONFIG["host_cpu"]]
    end

    def marker_matches?
      JSON.parse(marker_path.read).slice(
        "worker_storage_key",
        "workflow_id",
        "source_sha",
        "prepare_cache_format_version",
        "prepare_fingerprint"
      ) == {
        "worker_storage_key" => worker_storage_key,
        "workflow_id" => workflow.id,
        "source_sha" => snapshot.source_sha,
        "prepare_cache_format_version" => PreparedWorkspaceArchive::PREPARE_CACHE_FORMAT_VERSION,
        "prepare_fingerprint" => prepare_fingerprint
      }
    rescue JSON::ParserError
      false
    end

    # An entry stored from a namespace-only overlay held almost none of the
    # commit's files (the host saw an empty mount directory). Reusing it gave
    # graders a tree with no root .syrus.yml, so a tree missing any tracked
    # file is a miss and gets rebuilt.
    def tracked_tree_complete?(root)
      GitRunner.new(workflow: workflow).run("ls-files", "--deleted", chdir: root.to_s).strip.empty?
    rescue GitRunner::GitError
      false
    end

    def artifacts_match?(root)
      InstallArtifactManifest.matches?(root, JSON.parse(marker_path.read)["install_artifacts"])
    rescue Errno::ENOENT, JSON::ParserError
      false
    end

    def fingerprint_for(plan)
      PreparedWorkspaceArchive.prepare_fingerprint_for(plan, path: checkout_path)
    end

    def sanitized_worker_storage_key
      WorkerStorageIdentity.sanitize(worker_storage_key) || "unknown-worker"
    end

    def lock_path
      WorkflowWorkspace.scratch_path_for(workflow).join(
        PREPARE_CACHE_LOCK_ROOT,
        "#{Digest::SHA256.hexdigest(cache_key)}.lock"
      )
    end
  end

  class InstallArtifactManifest
    NODE_LOCKFILES = %w[pnpm-lock.yaml yarn.lock package-lock.json].freeze

    def self.capture(...)
      new(...).capture
    end

    def self.matches?(...)
      new(...).matches?
    end

    def self.valid?(root)
      root = Pathname.new(root)
      marker = root.join(PREPARED_MARKER)
      return false unless marker.file?

      matches?(root, JSON.parse(marker.read)["install_artifacts"])
    rescue JSON::ParserError
      false
    end

    def self.from_marker(root)
      root = Pathname.new(root)
      marker = root.join(PREPARED_MARKER)
      new(root, marker.file? ? JSON.parse(marker.read)["install_artifacts"] : nil)
    rescue JSON::ParserError
      new(root, nil)
    end

    def initialize(root, manifest = nil)
      @root = Pathname.new(root)
      @manifest = manifest
    end

    def capture
      { "node" => node_manifest, "python" => python_manifest }.compact
    end

    def matches?
      return !node_artifacts_expected? unless @manifest.is_a?(Hash)

      node_matches?(@manifest["node"]) && python_matches?(@manifest["python"])
    end

    def relocation_rebuild_paths
      return [] unless @manifest.is_a?(Hash)

      python = @manifest["python"]
      return [] unless python.is_a?(Hash) && python["path_bound"]
      return [] if python["prepared_root"] == root.expand_path.to_s

      [ python.fetch("path", ".venv") ]
    end

    private

    attr_reader :root

    def python_manifest
      venv = root.join(".venv")
      return nil unless venv.directory?

      scripts = Dir.glob(venv.join("bin", "*").to_s).filter_map do |script|
        next unless File.file?(script)

        first_line = File.open(script, "rb", &:gets).to_s
        Pathname.new(script).relative_path_from(root).to_s if first_line.start_with?("#!#{venv.expand_path}/")
      rescue ArgumentError, Errno::EACCES
        nil
      end
      return nil if scripts.empty?

      {
        "path" => ".venv",
        "prepared_root" => root.expand_path.to_s,
        "path_bound" => true,
        "scripts" => scripts.sort
      }
    end

    def python_matches?(manifest)
      return true if manifest.nil?
      return false unless manifest.is_a?(Hash)
      return false if relocation_rebuild_paths.any?

      Array(manifest["scripts"]).all? { |script| relative_path_exists?(script) }
    end

    def node_manifest
      return nil unless node_artifacts_expected?

      {
        "lockfile" => node_lockfile&.basename&.to_s,
        "lockfile_sha256" => node_lockfile && Digest::SHA256.file(node_lockfile).hexdigest,
        "package_json_sha256" => package_json_sha256,
        "bins" => expected_node_bins
      }.compact
    end

    def node_matches?(manifest)
      return !node_artifacts_expected? if manifest.nil?
      return false unless manifest.is_a?(Hash)
      return false unless node_metadata_matches?(manifest)

      Array(manifest["bins"]).all? do |bin|
        relative_path_exists?(bin)
      end
    end

    def node_metadata_matches?(manifest)
      lockfile = manifest["lockfile"].presence
      if lockfile
        path = root.join(lockfile)
        return false unless path.file?
        return false unless Digest::SHA256.file(path).hexdigest == manifest["lockfile_sha256"]
      end

      package_sha = manifest["package_json_sha256"].presence
      return true unless package_sha

      package_json = root.join("package.json")
      package_json.file? && Digest::SHA256.file(package_json).hexdigest == package_sha
    end

    def relative_path_exists?(relative_path)
      path = root.join(relative_path.to_s)
      path.file? || path.symlink?
    end

    def node_artifacts_expected?
      root.join("node_modules").directory? && (
        root.join("package.json").file? || NODE_LOCKFILES.any? { |name| root.join(name).file? }
      )
    end

    def node_lockfile
      NODE_LOCKFILES.map { |name| root.join(name) }.find(&:file?)
    end

    def package_json_sha256
      package_json = root.join("package.json")
      return nil unless package_json.file?

      Digest::SHA256.file(package_json).hexdigest
    end

    def expected_node_bins
      package_lock_declared_bins.presence || installed_node_bins
    end

    def package_lock_declared_bins
      package_lock = root.join("package-lock.json")
      return [] unless package_lock.file?

      packages = JSON.parse(package_lock.read)["packages"]
      return [] unless packages.is_a?(Hash)

      packages.flat_map do |package_path, package|
        bin_dir = node_bin_dir_for(package_path.to_s)
        next [] unless bin_dir

        node_bin_paths(package, bin_dir: bin_dir, fallback_name: package_path.to_s)
      end.uniq.sort
    rescue JSON::ParserError
      []
    end

    # npm links a package's executables into the `.bin` of the node_modules
    # directory that holds the package: `node_modules/.bin` for a top-level
    # package, `node_modules/a/node_modules/.bin` for a copy nested under `a`.
    # Expecting every bin at the top level demanded a `node_modules/.bin/sass`
    # that a lock holding only a nested sass never produces, so every restore
    # of the local prepare cache failed validation and each grader on a host
    # reinstalled the dependencies its neighbour had just installed.
    NODE_PACKAGE_PATH = %r{\A(?<modules>(?:.+/)?node_modules)/(?:@[^/]+/)?[^/]+\z}

    def node_bin_dir_for(package_path)
      match = NODE_PACKAGE_PATH.match(package_path)
      match && "#{match[:modules]}/.bin"
    end

    def installed_node_bins
      node_modules = root.join("node_modules")
      package_json_paths = node_modules.children.select(&:directory?).flat_map do |entry|
        if entry.basename.to_s.start_with?("@")
          entry.children.select(&:directory?).map { |child| child.join("package.json") }
        else
          [ entry.join("package.json") ]
        end
      end

      package_json_paths.flat_map { |path| bins_for_package(path) }
        .uniq
        .sort
    rescue Errno::ENOENT
      []
    end

    def bins_for_package(path)
      package = JSON.parse(path.read)
      node_bin_paths(package, fallback_name: package["name"])
    rescue Errno::ENOENT, JSON::ParserError
      []
    end

    # Named as npm names the links: a string `bin` takes the package's name,
    # and every name is reduced to its last segment, so `@scope/tool` links as
    # `tool`.
    def node_bin_paths(package, fallback_name:, bin_dir: "node_modules/.bin")
      return [] unless package.is_a?(Hash)

      raw = package["bin"]
      names =
        if raw.is_a?(Hash)
          raw.keys
        elsif raw.is_a?(String)
          [ package["name"].presence || fallback_name ]
        else
          []
        end

      names.filter_map do |name|
        name = File.basename(name.to_s.tr("\\:", "//"))
        next if name.blank? || name == "/"

        "#{bin_dir}/#{name}"
      end
    end
  end
end
