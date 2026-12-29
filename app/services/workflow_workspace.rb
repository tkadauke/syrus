require "fileutils"

# Per-Workflow workspace. One full clone at
# $SYRUS_DATA_ROOT/workflows/<workflow_id>/, lifecycle owned by the
# Workflow's terminal state transitions (not the individual Run).
#
# Cloning depth: we used to fetch with `--depth 50` to keep clones
# small, but the shallow window doesn't reach historical SHAs after
# rebases or force-pushes — stacked-PR checkouts then failed with
# "reference is not a tree". Full clones are slow on a per-Workflow
# basis but correct. The plan is to switch to a shared bare clone
# plus per-Workflow worktrees (one fetch, many cheap checkouts),
# which fixes both the cost and the correctness side. Until then,
# pay the clone cost.
#
# All Steps + Runs in a Workflow share this workspace. That's the
# whole point of the v1 chain: implement commits locally, summarize
# same-workflow session continuations in the same workspace (and finds the prior session's
# JSONL on disk where claude already wrote it, no DB roundtrip),
# pr_open / push run `git push` from the same workspace's HEAD.
#
# Concurrency note: per-Job SQ concurrency means two Workflows on
# the same Job never run simultaneously. The workspace path is
# unique per Workflow id, so two concurrent Workflows on different
# Jobs (or different Workflows on the same Job in sequence) never
# share a path.
class WorkflowWorkspace
  include WorkspaceGitTransportPreference

  EXCLUDE_ENTRY = ".syrus/".freeze
  # Advisory OS-level lock sentinel. ProcessRunner takes a shared flock on
  # this file for the duration of any subprocess it spawns in this
  # workspace; cleanup_for takes a non-blocking exclusive flock before
  # rm_rf so a still-alive process (whose Run the reconciler already
  # declared dead based on the slower heartbeat/poll signal) can't have
  # its working directory deleted out from under it.
  LOCK_SENTINEL = ".workspace.lock".freeze
  # Sibling directory holding the per-workflow lock files.
  LOCK_DIR = ".locks".freeze
  PREPARATION_LOCK_DIR = ".preparation-locks".freeze

  # Per-workflow scratch that is derived from the workspace but is not part
  # of it: grader checkouts, prepare caches, archive staging. See
  # .scratch_path_for.
  SCRATCH_DIR = "workflow-scratch".freeze
  LS_REMOTE_OBJECT_ID_PATTERN = /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/.freeze

  # A branch that an earlier Step built *inside* this workspace and that the
  # rest of the Workflow must operate on. A merge train's integration branch
  # is the motivating case: it is assembled locally by `merge_train_build`
  # and, until it is published, exists on exactly one worker's disk.
  #
  # Workspaces live under $SYRUS_DATA_ROOT, which is node-local storage, but
  # each Run is an independent Solid Queue job that any worker may claim. So
  # a Workflow routinely resumes on a machine where `path` does not exist and
  # gets re-cloned. For an ordinary Job that is survivable -- the work is
  # committed on a published branch, so the clone reproduces it. For a merge
  # train it was not: the integration branch wasn't on the remote, the clone
  # fell through to `job.branch_name`, and every subsequent Step graded,
  # repaired and (at land time) would have force-pushed a single *member*
  # branch while reporting on the train. Recording the branch here makes that
  # requirement explicit, so it is either honored or raised, never guessed.
  REQUIRED_BRANCH_ARTIFACT = "workspace_required_branch".freeze
  CLONE_CHECKOUT_RECOVERY_ARTIFACT = "clone_checkout_recovery".freeze

  # Raised when the workspace cannot be put on the Workflow's required
  # branch. Callers should treat this as fatal for the Step: continuing means
  # operating on the wrong tree.
  #
  # A site that knows why declares it (`problem_code:` plus evidence), so the
  # failure is classified where it is raised rather than from this message.
  class RequiredBranchUnavailable < StandardError
    attr_reader :problem_code, :evidence

    def initialize(message = nil, problem_code: nil, evidence: {})
      super(message)
      @problem_code = problem_code&.to_sym
      @evidence = evidence.to_h
    end

    def declared_problem
      case problem_code
      when :base_branch_missing then FailureProblems::Workspace.base_branch_missing(**evidence)
      when :required_commit_unavailable then FailureProblems::Workspace.required_commit_unavailable(**evidence)
      end
    end
  end

  # `git ls-remote` found no head for a branch the workspace must clone. It is
  # a GitError so existing rescues keep working, and it declares its Problem.
  class MissingRemoteBranch < GitRunner::GitError
    attr_reader :branch, :repository_slug

    def initialize(command, exit_status, output, branch:, repository_slug:)
      @branch = branch
      @repository_slug = repository_slug
      super(command, exit_status, output, kind: :missing_ref)
    end

    def declared_problem
      FailureProblems::Workspace.base_branch_missing(branch: branch, repository: repository_slug)
    end
  end

  # Setup found a checkout with no valid HEAD and refused to discard it because
  # an agentic step may have produced commits that exist nowhere else. It
  # declares its own Problem, so nothing re-reads its prose: a merge-train
  # workspace has to be rebuilt from member branches, any other needs operator
  # review.
  class RecloneRefused < GitRunner::GitError
    attr_reader :workflow_trigger_kind, :workspace_path

    def initialize(command, exit_status, output, workflow_trigger_kind:, workspace_path:)
      @workflow_trigger_kind = workflow_trigger_kind.to_s
      @workspace_path = workspace_path.to_s
      super(command, exit_status, output)
    end

    def declared_problem
      code = workflow_trigger_kind == "merge_train" ? :merge_train_rebuild_required : :git_state_corrupt
      FailureProblems.declare(code, { workspace_path: workspace_path, refused_reclone: true })
    end
  end

  # Raised when a fresh checkout of a Workflow that already produced work can
  # be rebuilt neither from its branch nor from a durable checkpoint. Creating
  # the branch off the base instead would silently drop the work.
  class WorkflowProgressUnavailable < StandardError; end

  attr_reader :path, :branch_name

  def self.data_root
    Pathname.new(ENV["SYRUS_DATA_ROOT"] || File.expand_path("~/.syrus"))
  end

  def self.path_for(workflow)
    data_root.join("workflows", workflow.id.to_s)
  end

  # Beside the workspace, NOT inside it -- the same rule as the lock below,
  # for the same reason, one level up.
  #
  # Grader checkouts and their prepare caches used to live at
  # <workspace>/.syrus/immutable-checkouts/. A grader is routinely the first
  # thing a given worker runs for a workflow whose workspace was cloned on a
  # different node, and creating that scratch directory created the workspace
  # path too -- an empty shell with no .git in it. Every later step on that
  # node then found `path.exist?` true, concluded the checkout was broken,
  # and recloned: 130 runs on one production day, each one re-cloning the
  # repository and deleting the scratch tree -- prepare cache included --
  # that the shell was made of. The same lie reached everything else that
  # asks whether a workflow still has a workspace here: the work-engine
  # reconciler stopped reporting genuinely missing workspaces, and
  # RepairPlanner planned retries in place on workers holding no checkout.
  # Keeping the scratch out of the workspace restores the only invariant
  # that mattered: the workspace directory exists if and only if something
  # cloned a checkout into it.
  def self.scratch_path_for(workflow)
    data_root.join(SCRATCH_DIR, workflow.id.to_s)
  end

  # Beside the workspaces, NOT inside the one it guards.
  #
  # ProcessRunner takes this lock around every subprocess it spawns, and the
  # clone that creates the workspace is one of them -- so with the sentinel
  # inside, locking `mkdir_p`d the destination and dropped a file in it, and
  # `git clone` then refused the non-empty directory. The lock made its own
  # clone impossible. Keeping it outside also means git never sees it, so it
  # needs no .git/info/exclude entry to stay invisible.
  def self.lock_path_for(workflow)
    data_root.join("workflows", LOCK_DIR, "#{workflow.id}.lock")
  end

  def self.preparation_lock_path_for(workflow)
    data_root.join("workflows", PREPARATION_LOCK_DIR, "#{workflow.id}.lock")
  end

  # These sentinels carry no data. A bad descriptor at close means there is
  # nothing left to close. Keep acquisition and protected work outside the
  # rescue so their errors still reach the caller.
  def self.with_lock_file(lock_path)
    FileUtils.mkdir_p(lock_path.dirname)
    file = File.open(lock_path, File::CREAT | File::RDWR)
    yield file
  ensure
    begin
      file&.close
    rescue Errno::EBADF => e
      Rails.logger.warn("[WorkflowWorkspace] closing #{lock_path}: #{e.message}")
    end
  end

  def self.agent_home_for(workflow, provider)
    data_root.join("agent_homes", "jobs", workflow.job_id.to_s, provider.to_s)
  end

  # How long a remote owner may go unseen before this process concludes its
  # workspace is gone. The live-queue check uses a two-minute heartbeat
  # window, and a remote worker's heartbeats can gap past that while it is
  # busy; a gap is "unknown, check later", not "missing".
  REMOTE_OWNER_GONE_AFTER = Run::STALE_HEARTBEAT_THRESHOLD

  # Whether the workspace was recorded on another worker's storage, so this
  # process's own disk says nothing about it.
  def self.remote_owned?(workflow)
    storage_key = workflow.worker_storage_key.presence
    return storage_key != WorkerStorageIdentity.queue_key if storage_key

    host = workflow.worker_hostname.presence
    host.present? && host != SyrusVersion.hostname
  end

  # True when the workspace lives on another worker that is live now or was
  # seen recently enough that its absence here proves nothing. Only a remote
  # owner silent past REMOTE_OWNER_GONE_AFTER (or a workspace this process
  # owns) lets local-disk checks conclude it is missing.
  def self.remote_owner_may_hold_workspace?(workflow, now: Time.current)
    return false unless remote_owned?(workflow)
    return true if remote_live_worker_workspace?(workflow)

    cutoff = now - REMOTE_OWNER_GONE_AFTER
    host = workflow.worker_hostname.presence
    owner_seen = host.present? &&
      InstanceVersion.where(hostname: host, role: "worker").where("last_heartbeat_at >= ?", cutoff).exists?
    owner_seen || workflow.runs.active.where("last_heartbeat_at >= ?", cutoff).exists?
  end

  def self.remote_live_worker_workspace?(workflow)
    storage_key = workflow.worker_storage_key.presence
    if storage_key.present?
      current_key = WorkerStorageIdentity.queue_key
      return storage_key != current_key && InstanceVersion.worker_queue_live?(Workflow.resume_queue_name(storage_key))
    end

    host = workflow.worker_hostname
    host.present? && host != SyrusVersion.hostname && InstanceVersion.worker_live?(host)
  end

  # Read the committed-but-not-pushed diff (three-dot vs default
  # branch) and list of uncommitted files from the workflow's
  # workspace. Returns nil when: workspace doesn't exist, workflow
  # isn't failed with intact workspace, or there are no changes.
  # Errors are swallowed so callers don't need to rescue.
  def self.local_diff_for(workflow)
    path = path_for(workflow)
    return nil unless path.exist? && workflow.failed? && workflow.cleaned_up_at.nil?

    git = GitRunner.new
    default_ref = base_ref_for(workflow.job)
    committed   = git.run("diff", "#{default_ref}...HEAD", chdir: path.to_s).strip
    uncommitted = git.run("status", "--short", chdir: path.to_s).strip

    return nil if committed.empty? && uncommitted.empty?

    { committed: committed, uncommitted: uncommitted }
  rescue StandardError => e
    Rails.logger.warn("[WorkflowWorkspace] local_diff_for failed for workflow ##{workflow.id}: #{e.class}: #{e.message}")
    nil
  end

  def self.grade_log_for(run, name)
    return nil unless run&.workflow
    return nil unless name.to_s.match?(RepoGradePlan::NAME_PATTERN)

    path = path_for(run.workflow).join(".syrus", "grade-output", "iteration-#{run.iteration}", "#{name}.log")
    return path.binread if path.file?

    db_log = run.job_logs.where(kind: "grade_log").order(:sequence).pluck(:chunk).join
    return db_log if db_log.present? || run.running?

    stored_grade_output_for(run, name)
  rescue StandardError => e
    Rails.logger.warn("[WorkflowWorkspace] grade_log_for failed for Run ##{run&.id}: #{e.class}: #{e.message}")
    nil
  end

  def self.stored_grade_output_for(run, name)
    step = run.step
    return nil unless step&.kind == "grader"
    return nil unless step.details.is_a?(Hash)
    return nil unless step.details["name"] == name

    step.details["output"]
  end

  # Class-level cleanup so the Workflow's AASM terminal-transition
  # callback can fire it without instantiating the full workspace.
  # Best-effort: if the path is gone or unreadable, swallow. Stamps
  # `cleaned_up_at` on the Workflow so the UI ("Retry from failed
  # step" button) and WorkflowWorkspacePruneJob can tell the
  # workspace is no longer on disk. Stamped even when the dir was
  # already gone — the state we care about is "not on disk", not
  # "we did the rm_rf."
  #
  # IMPORTANT: `cleaned_up_at` is only set when the directory is
  # confirmed absent after the rm_rf. If rm_rf silently fails to
  # remove the directory (e.g. permissions), we log a warning and
  # leave `cleaned_up_at` nil so WorkflowWorkspacePruneJob retries
  # rather than treating a still-present dir as already gone.
  # A workspace lives on the data root of the worker that ran the workflow.
  # Skip cleaning it here ONLY when another *live* worker data root owns it —
  # under local-disk multi-worker its disk is unreachable from here, and
  # cleaning would falsely stamp cleaned_up_at while the real workspace
  # persists on the owning root. Everything else is cleanable here:
  #   - no recorded storage key/host (legacy / not stamped),
  #   - it ran on this storage root,
  #   - the recorded storage root is not live (pod/node gone or old hostname
  #     without a live worker).
  def self.cleanable_here?(workflow)
    !remote_owner_may_hold_workspace?(workflow)
  end

  def self.cleanup_for(workflow, force_local: false, actor: "workflow_workspace", reason: "workflow cleanup")
    unless force_local || cleanable_here?(workflow)
      Rails.logger.debug("[WorkflowWorkspace] skip cleanup for Workflow ##{workflow.id}: storage_key=#{workflow.worker_storage_key} host=#{workflow.worker_hostname}")
      return
    end

    if workflow.cleanup_blocked_by_active_descendants?
      Rails.logger.info("[WorkflowWorkspace] cleanup deferred for Workflow ##{workflow.id}: active steps, runs, or spawned processes remain")
      return false
    end

    p = path_for(workflow)
    scratch = scratch_path_for(workflow)
    agent_home = data_root.join("agent_homes", "jobs", workflow.job_id.to_s)
    lock_file = nil

    # The durability gate keeps a workspace whose commits exist nowhere else.
    # Only the workspace can hold such commits: with none on this data root
    # there is nothing here to lose (and the check itself would run git in a
    # directory that does not exist). The scratch tree is derived data, so it
    # goes even when the workspace has to stay -- a deferred workspace used to
    # keep tens of gigabytes of grader checkouts beside it for good.
    #
    # There is nothing left to recover when the Job is closed, or when the
    # Workflow was already cleaned up (a stray copy on another worker being
    # removed by a forced local cleanup); the guard only protects open work.
    undurable_run = new(workflow).send(:undurable_successful_mutation_run) if p.exist? && !recovery_moot?(workflow)

    if p.exist? || scratch.exist?
      lock_file = acquire_exclusive_lock(workflow)
      unless lock_file
        Rails.logger.info("[WorkflowWorkspace] cleanup deferred for Workflow ##{workflow.id}: workspace lock is held by a live process")
        return false
      end
    end

    if undurable_run
      remove_scratch!(scratch)
      Rails.logger.warn("[WorkflowWorkspace] cleanup deferred for Workflow ##{workflow.id}: successful mutation Run ##{undurable_run.id} has no verified durable checkpoint, published branch, or descendant source snapshot")
      return false
    end

    Rails.logger.info("[WorkflowWorkspace] cleanup start for Workflow ##{workflow.id} at #{p}")

    # rm_rf unlinks the lock file's path along with the rest of the
    # directory, but the fd stays valid (and the flock held) until we
    # close it below — POSIX keeps an unlinked-but-open inode alive.
    ImmutableSourceCheckoutOverlay.unmounts_under(p, log: ->(message) { Rails.logger.info(message) }) if p.exist?
    FileUtils.rm_rf(p.to_s) if p.exist?
    remove_scratch!(scratch)
    FileUtils.rm_rf(agent_home.to_s) if agent_home.exist?
    # The lock lives beside the workspace now, so removing the workspace no
    # longer removes it. Unlink the path while still holding the fd -- POSIX
    # keeps the inode (and the flock) alive until we close it below.
    FileUtils.rm_f(lock_path_for(workflow).to_s)
    # The preparation lock lives beside the workspaces too; a terminal
    # Workflow prepares nothing more, so its file is only clutter -- one per
    # Workflow, forever, if left.
    FileUtils.rm_f(preparation_lock_path_for(workflow).to_s)

    if p.exist?
      Rails.logger.warn("[WorkflowWorkspace] rm_rf completed but #{p} still present for Workflow ##{workflow.id} — will retry on next prune pass")
      return
    end

    WorkflowWorkspaceLifecycle.cleaned_up!(workflow, actor: actor, reason: reason) if workflow.persisted?
    Rails.logger.info("[WorkflowWorkspace] cleanup done for Workflow ##{workflow.id}")
  rescue StandardError => e
    Rails.logger.warn("[WorkflowWorkspace] cleanup failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
  ensure
    if lock_file
      lock_file.flock(File::LOCK_UN)
      lock_file.close
    end
  end

  def self.recovery_moot?(workflow)
    workflow.cleaned_up_at.present? || workflow.job&.closed?
  end
  private_class_method :recovery_moot?

  def self.remove_scratch!(scratch)
    return unless scratch.exist?

    ImmutableSourceCheckoutOverlay.unmounts_under(scratch, log: ->(message) { Rails.logger.info(message) })
    FileUtils.rm_rf(scratch.to_s)
  end
  private_class_method :remove_scratch!

  # Non-blocking acquire, held by the caller across the actual rm_rf: if
  # a ProcessRunner-held shared flock is present, LOCK_EX|LOCK_NB fails
  # immediately (returns false rather than raising) and we return nil so
  # cleanup_for can bail out without touching the filesystem. Returning
  # the still-open, still-locked file (rather than releasing it here) is
  # what closes the check-then-act race: nothing can acquire a
  # conflicting shared lock between "we confirmed no one's using this
  # workspace" and "we deleted it," because we're still holding the
  # exclusive lock for that entire window.
  def self.acquire_exclusive_lock(workflow)
    lock_path = lock_path_for(workflow)
    FileUtils.mkdir_p(lock_path.dirname)
    lock_file = File.open(lock_path, File::CREAT | File::RDWR)
    return lock_file if lock_file.flock(File::LOCK_EX | File::LOCK_NB)

    lock_file.close
    nil
  end
  private_class_method :acquire_exclusive_lock

  def initialize(workflow, git: nil, log: nil)
    @workflow = workflow
    @job = workflow.job
    @repository = @job.repository
    @git = git || GitRunner.new(workflow: workflow)
    @path = self.class.path_for(workflow)
    @required_branch = @workflow.artifact(REQUIRED_BRANCH_ARTIFACT).presence
    @branch_name = @required_branch ||
      @workflow.artifact(RebaseTarget::BRANCH_ARTIFACT).presence ||
      @job.branch_name.presence ||
      initial_branch_name
    @env = { "GIT_TERMINAL_PROMPT" => "0" }
    @log = log
  end

  # Idempotent. The first Run on the first Step pays the clone cost;
  # subsequent Runs across the rest of the Workflow's chain find the
  # workspace already there and either no-op (clean working tree) or
  # restore-to-clean (retry-within-step after a crashed prior Run).
  #
  # Restore semantics on retry: committed work survives, uncommitted
  # edits don't.
  #
  # Fresh-clone path sweeps all sibling workflows' workspaces before
  # cloning. Per-Job SQ concurrency guarantees the siblings are terminal
  # so no live workspace is touched. This caps disk at one workspace
  # per Job — the largest contributor to PVC fill on wedged stacks.
  def setup
    with_preparation_lock { setup_locked }
  end

  def setup_locked
    # Another setup may have consumed the pin while we waited for the lock.
    pending = @workflow.workflow_artifact_values.find_by(key: "pending_source_retry")&.value
    return restore_source_retry!(pending) if pending

    prepare_checkout!
  end

  class RetrySourceUnavailable < WorkflowProgressUnavailable
    def declared_problem = FailureProblems.declare(:workspace_recovery_failed, {})
  end

  # The Run can already be terminal while its subprocess still holds a
  # shared lock. Never move that process's working directory out from under it.
  def self.quarantine_for_retry!(workflow, path)
    lock = acquire_exclusive_lock(workflow)
    unless lock
      raise PreparationLockUnavailable.new(lock_path: lock_path_for(workflow), error: Errno::EWOULDBLOCK.new)
    end

    root = scratch_path_for(workflow).join("replaced-workspaces")
    FileUtils.mkdir_p(root)
    File.rename(path, root.join(SecureRandom.uuid))
  ensure
    lock&.close
  end

  # Under the preparation lock, preserve the old directory for diagnostics.
  # Keep the request pending on any error, including a ref moving after preflight.
  def restore_source_retry!(pending)
    self.class.quarantine_for_retry!(@workflow, path) if path.exist? || path.symlink?
    @recovery_checkpoint_ref = pending.fetch("ref")
    prepare_checkout!(expected_sha: pending.fetch("sha"))
    @workflow.delete_artifacts!("pending_source_retry")
  ensure
    @recovery_checkpoint_ref = nil
  end

  def prepare_checkout!(expected_sha: nil)
    refuse_exhausted_clone_checkout_recovery!
    if @workflow.trigger_kind == Workflows::BreakGlassRepair.trigger_kind &&
        @workflow.artifact("manual_agentic_run_base") == "failed_workflow_workspace"
      BreakGlass::Workspace.new(@workflow, path).prepare! do |staged, ref|
        checkout_repair_source(staged, ref)
      end
      ensure_exclude_entry
    elsif path.exist?
      recover_invalid_checkout_if_safe!
      ensure_exclude_entry
      ensure_clean_working_tree
    else
      sweep_sibling_workspaces!
      clone_and_checkout
      WorkflowWorkspaceLifecycle.created!(@workflow) unless expected_sha
      ensure_exclude_entry
      record_stack_base_preparation!
    end
    configure_git_author
    verify_required_branch!
    return unless expected_sha

    raise RetrySourceUnavailable, "Retry checkout does not match the recorded source revision" unless head_sha == expected_sha

    WorkflowWorkspaceLifecycle.created!(@workflow)
  end

  private :prepare_checkout!, :restore_source_retry!

  # Rebuild a missing checkout from a ref whose object identity was already
  # verified by the recovery state machine. Keeping this override in memory
  # avoids changing the Workflow's normal checkout contract for later Runs.
  def reconstruct_from!(ref)
    raise ArgumentError, "workspace already exists at #{path}" if path.exist?

    @recovery_checkpoint_ref = ref
    setup
  ensure
    @recovery_checkpoint_ref = nil
  end

  def cleanup
    self.class.cleanup_for(@workflow)
  end

  # The git ref for this Job's base branch inside the workspace. For stacked
  # Jobs this is the parent branch, matching the PR base. For fork→upstream
  # Jobs it's the fetched upstream tip (`upstream/<default>`). Used for branch
  # creation and for the three-dot diff base.
  def base_ref
    if base_on_upstream_default? && @workflow.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT).blank?
      "upstream/#{@job.base_default_branch}"
    else
      "origin/#{base_branch}"
    end
  end

  def base_branch
    @base_branch ||= RebaseTarget.branch_for(job: @job, workflow: @workflow)
  end

  # SHA/ref-agnostic form usable without an instance (class method used by
  # local_diff_for on a failed workflow's on-disk workspace).
  def self.base_ref_for(job, workflow: nil)
    branch = RebaseTarget.branch_for(job: job, workflow: workflow)

    if job.base_on_upstream_default? && workflow&.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT).blank?
      "upstream/#{job.base_default_branch}"
    else
      "origin/#{branch}"
    end
  end

  # Makes commits an earlier Step recorded -- an Implement Run's base or head
  # -- present in this checkout, and returns the ones that still are not.
  #
  # Nothing guarantees the checkout a later Step runs in is the one that made
  # them. A workspace lost with its worker is rebuilt from the latest durable
  # checkpoint, and a Run resumed on a worker without the workspace clones it
  # fresh from the Job's branch: either way an older iteration's commit can be
  # absent. A review that then froze evidence against it failed, and the
  # reconciler threw the implementation away with a whole-workflow retry.
  #
  # The commits were published: every mutation Run pushes a checkpoint ref,
  # and a checkpoint whose base is the wanted commit descends from it. Fetch
  # those refs (kept locally under the same name, so a later gc cannot prune
  # what was fetched), then the Job's branch, then the commit by id.
  def ensure_commits_present!(shas)
    missing = Array(shas).compact_blank.uniq.reject { |sha| git_object_present?(sha) }
    return [] if missing.empty?

    durable_refs_containing(missing).each do |ref|
      break if missing.empty?

      fetch_durable_ref(ref)
      missing.reject! { |sha| git_object_present?(sha) }
    end
    missing.each { |sha| ensure_commit_available!(sha) }
    missing.reject { |sha| git_object_present?(sha) }
  end

  private

  # Solid Queue normally serializes Runs for one Job, but retries and manual
  # repair can still enter workspace preparation concurrently. Keep the lock
  # outside the checkout: clone is allowed to create the destination, and a
  # worker crash releases the flock without leaving an in-workspace sentinel.
  def with_preparation_lock
    lock_path = self.class.preparation_lock_path_for(@workflow)
    self.class.with_lock_file(lock_path) do |lock|
      acquire_preparation_lock!(lock, lock_path)
      begin
        yield
      ensure
        begin
          lock.flock(File::LOCK_UN)
        rescue *REFUSED_LOCK_ERRORS => e
          # Closing the sentinel releases the lock even if macOS refuses LOCK_UN.
          Rails.logger.warn("[WorkflowWorkspace] unlocking #{lock_path}: #{e.message}")
        end
      end
    end
  end

  # A macOS worker's kernel now and then refuses flock on this lock file with
  # ENOTSUP even though nothing else holds it; the next call succeeds. The
  # refusal is about the lock call, not the workspace, so it is retried here
  # and, if it persists, declared as a retryable Problem instead of escaping
  # as an unclassified error that escalates to the operator.
  PREPARATION_LOCK_ATTEMPTS = 5
  PREPARATION_LOCK_RETRY_DELAY = 0.2
  REFUSED_LOCK_ERRORS = [ Errno::ENOTSUP, Errno::ENOLCK ].freeze

  class PreparationLockUnavailable < StandardError
    attr_reader :lock_path, :errno_class

    def initialize(lock_path:, error:)
      @lock_path = lock_path.to_s
      @errno_class = error.class.name
      super("workspace preparation lock #{@lock_path} unavailable: #{error.class}: #{error.message}")
    end

    def problem
      FailureProblems::Workspace.lock_refused(lock_path: lock_path, errno: errno_class)
    end
  end

  def acquire_preparation_lock!(lock, lock_path)
    attempt = 0
    begin
      attempt += 1
      lock.flock(File::LOCK_EX)
    rescue *REFUSED_LOCK_ERRORS => e
      raise PreparationLockUnavailable.new(lock_path: lock_path, error: e) if attempt >= PREPARATION_LOCK_ATTEMPTS

      sleep(PREPARATION_LOCK_RETRY_DELAY)
      retry
    end
  end

  def durable_refs_containing(shas)
    checkpoint_refs = RunCheckpoint.published.where(job_id: @job.id)
      .where("commit_sha IN (:shas) OR base_sha IN (:shas)", shas: shas)
      .recent.pluck(:remote_ref)
    branch = @job.branch_name.presence
    (checkpoint_refs + Array(branch && "refs/heads/#{branch}")).uniq
  end

  def fetch_durable_ref(ref)
    local_ref = ref.start_with?("refs/heads/") ? "refs/syrus/fetched/#{ref.delete_prefix('refs/heads/')}" : ref
    authenticated_git("git_workflow_fetch_missing_commit") do |url|
      @git.run("fetch", "--no-tags", url, "+#{ref}:#{local_ref}", chdir: path.to_s, env: @env)
    end
  rescue GitRunner::GitError => e
    notify("could not fetch #{ref} for a missing commit: #{e.message.lines.first&.strip}")
  end

  def checkout_repair_source(staged, ref)
    destination = @path
    @path = staged
    @recovery_checkpoint_ref = ref
    clone_and_checkout
    head_sha
  ensure
    @path = destination
    @recovery_checkpoint_ref = nil
  end

  # Delete every other terminal workflow's workspace on this Job before
  # cloning a fresh one. Per-Job SQ concurrency ensures nothing else is
  # running, so all siblings are guaranteed to be terminal. Stamping
  # cleaned_up_at on each sibling lets retry_available? return false for
  # them immediately, preventing stale "Retry from failed step" buttons.
  def sweep_sibling_workspaces!
    @job.workflows.where.not(id: @workflow.id).find_each do |sibling|
      next unless sibling.terminal?
      Rails.logger.info("[WorkflowWorkspace] eager sweep of sibling Workflow ##{sibling.id} for #{@job.slug}")
      self.class.cleanup_for(sibling)
    end
  rescue StandardError => e
    Rails.logger.warn("[WorkflowWorkspace] sweep_sibling_workspaces! failed for #{@job.slug}: #{e.class}: #{e.message}")
  end

  # The last line of defence before a Step acts on the tree. An existing
  # workspace can be on the wrong branch too: a Run that crashed mid-chain,
  # a Step that left a member branch checked out, or a workspace this worker
  # rebuilt for a different purpose. Checking out the required branch is fine
  # when it is present locally; inventing it is not.
  def verify_required_branch!
    return if @required_branch.blank?
    return if git_operation_in_progress?

    head = current_branch_name
    if head == @required_branch
      ensure_required_branch_tip!
      return
    end

    unless local_branch_exists?(@required_branch)
      raise RequiredBranchUnavailable,
            "workspace for Workflow ##{@workflow.id} must be on '#{@required_branch}' " \
            "but is on '#{head}', and that branch does not exist in the workspace"
    end

    @git.run("switch", "--", @required_branch, chdir: path.to_s)
    Rails.logger.info(
      "[WorkflowWorkspace] Workflow ##{@workflow.id} moved from '#{head}' to required branch '#{@required_branch}'"
    )
    ensure_required_branch_tip!
  end

  def current_branch_name
    @git.run("rev-parse", "--abbrev-ref", "HEAD", chdir: path.to_s).strip
  rescue GitRunner::GitError
    ""
  end

  def local_branch_exists?(branch)
    @git.run("rev-parse", "--verify", "--quiet", "refs/heads/#{branch}", chdir: path.to_s)
    true
  rescue GitRunner::GitError
    false
  end

  # A conflict-resolution step must inherit Git's index and operation metadata
  # exactly as the preceding mechanical step left them. Mid-rebase HEAD is
  # detached, and both checkout and restore reject an unmerged index; treating
  # that state like an ordinary dirty retry prevents the resolving agent from
  # ever starting.
  def git_operation_in_progress?
    %w[rebase-merge rebase-apply MERGE_HEAD REVERT_HEAD CHERRY_PICK_HEAD].any? do |name|
      git_path = @git.run("rev-parse", "--git-path", name, chdir: path.to_s).strip
      next false if git_path.blank?

      pathname = Pathname.new(git_path)
      File.exist?(pathname.absolute? ? pathname : path.join(pathname))
    end
  rescue GitRunner::GitError
    false
  end

  def initial_branch_name
    if @job.cron?
      "syrus/scheduled-#{@job.origin_id}-#{@job.id}"
    elsif local_source_path
      "syrus/local-#{@job.id}"
    elsif @job.direct?
      "syrus/direct-#{@job.id}"
    elsif @job.main_grader?
      @repository.default_branch
    elsif @job.deploy_job?
      @repository.default_branch
    elsif @job.external_pr?
      "external-pr-#{@job.external_pr_number}-#{@job.id}"
    else
      "syrus/issue-#{@job.issue_number}-#{@job.id}"
    end
  end

  def local_source_path
    @workflow.artifact("local_source_path").presence
  end

  # Use the authenticated URL for clone + ls-remote + fetch (the
  # only operations that talk to origin). Scrub the persisted
  # `origin` URL after clone so the token doesn't sit in
  # .git/config indefinitely; subsequent operations pass the
  # authenticated URL transiently in argv (same pattern push uses).
  def authenticated_url
    @repository.authenticated_url(user: @job.user)
  end

  def clone_and_checkout
    FileUtils.mkdir_p(path.dirname)
    reclaim_partial_clone!
    if local_source_path
      clone_local_source
      return
    end

    validate_clone_checkout_branch!

    begin
      clone_via_transport!(
        repository: @repository, user: @job.user, dest: path,
        clone_args: [ "--branch", clone_checkout_branch, "--no-tags" ], env: @env
      ) do |retry_env|
        clone_from_host!(retry_env)
      end
    rescue GitRunner::GitError => e
      if clone_checkout_failure?(e)
        recover_clone_checkout_failure!(e)
      elsif remote_repo_empty?
        notify("remote #{@repository.slug} has no branches — auto-initializing '#{clone_checkout_branch}' before continuing")
        initialize_empty_remote!
      else
        raise e
      end
    end

    finish_remote_clone_checkout!
  end

  def finish_remote_clone_checkout!
    @git.run("remote", "set-url", "origin", @repository.remote_url, chdir: path.to_s)

    if commit_sha_revision?
      checkout_commit_sha!
      return
    end

    if base_revision?
      checkout_base_revision!
      return
    end

    if @job.main_grader?
      checkout_main_sha!
      return
    end

    if @job.deploy_job?
      checkout_deploy_sha!
      return
    end

    # Fork → upstream: fetch the in-instance upstream's default branch so the
    # work branch bases off (and diffs against) the upstream, not the fork.
    fetch_upstream_base! if base_on_upstream_default?

    if checkpoint_ref.present?
      checkout_checkpoint_ref!
      return
    end

    if @job.external_pr?
      checkout_external_pr!
      return
    end

    # `git clone --branch` already created and checked out this local branch.
    # Fetching the same ref into it below is both redundant and rejected by
    # Git because the destination branch is currently checked out.
    return if @required_branch.present? && clone_checkout_branch == @required_branch

    remote_sha = nil
    unless skip_existing_branch_checkout?
      # Check whether the target branch already exists on origin
      # (follow-up Workflows on a Job that already has a branch from
      # a prior Initial). Use the authenticated URL — ls-remote
      # against origin's name would fall back to anonymous after
      # the scrub below.
      remote_output = authenticated_git("git_workflow_ls_remote") do |url|
        @git.run(
          "ls-remote", "--heads", url,
          "refs/heads/#{@branch_name}",
          chdir: path.to_s, env: @env
        )
      end
      remote_sha = ls_remote_ref_sha(remote_output, "refs/heads/#{@branch_name}")
    end

    recover_unpublished_direct_branch_if_missing!(remote_sha)

    if remote_sha.present?
      # remote_sha comes from a structurally valid ls-remote ref line from the
      # authoritative GitHub read above; pass it as verify_sha so a mirror that
      # hasn't caught up to the branch's latest push falls back instead of
      # silently reusing an older commit here.
      fetch_via_transport!(
        repository: @repository, user: @job.user, verify_sha: remote_sha,
        refspec: "refs/heads/#{@branch_name}:refs/heads/#{@branch_name}", chdir: path.to_s, env: @env
      ) do
        authenticated_git("git_workflow_fetch_branch") do |url|
          @git.run(
            "fetch", url,
            "refs/heads/#{@branch_name}:refs/heads/#{@branch_name}",
            chdir: path.to_s, env: @env
          )
        end
      end
      @git.run("switch", "--", @branch_name, chdir: path.to_s)
    elsif @required_branch.present?
      # A required branch is one an earlier Step *built*. Creating an empty
      # one off the base tip would look identical to the real thing to every
      # later Step while containing none of the integrated work, so this is
      # the one case where a missing branch has to stop the Workflow.
      expected_sha = required_branch_expected_sha
      if expected_sha.present? && required_branch_checkpoint_for(expected_sha).present?
        restore_required_branch_expected_sha!(expected_sha)
        return
      end

      raise RequiredBranchUnavailable.new(
        "Workflow ##{@workflow.id} requires branch '#{@required_branch}', " \
        "which is not on #{@repository.slug}",
        problem_code: :base_branch_missing,
        evidence: { branch: @required_branch, repository: @repository.slug }
      )
    elsif restore_durable_workflow_progress!
      return
    elsif published_job_branch_required?
      raise WorkflowProgressUnavailable,
            "Workflow ##{@workflow.id} must start from published branch '#{@branch_name}', " \
            "which is not on #{@repository.slug}; refusing to substitute the base branch"
    elsif base_on_upstream_default?
      # New branch based on the upstream's default tip, not the fork's default.
      @git.run("checkout", "-b", @branch_name, base_ref, chdir: path.to_s)
    else
      @git.run("checkout", "-b", @branch_name, chdir: path.to_s)
    end

    checkout_main_sha!
  end

  # What a write probe of the workspace filesystem reports after a clone
  # checkout failure (see #checkout_filesystem_state). A full disk is a
  # property of the host, not of the work: the prune job frees it. It gets the
  # one local reconstruction like any transient failure, and a failure caused
  # by it never blocks the Workflow's later setups (NY50). A filesystem that
  # refuses writes will refuse the reconstruction too.
  CAPACITY_ERRNOS = [ Errno::ENOSPC, Errno::EDQUOT ].freeze
  PERMISSION_ERRNOS = [ Errno::EACCES, Errno::EPERM, Errno::EROFS ].freeze

  def clone_from_host!(retry_env)
    @git.run(
      "clone", "--branch", clone_checkout_branch, "--no-tags", authenticated_url, path.to_s,
      env: @env.merge(retry_env.to_h)
    )
  end

  def recover_clone_checkout_failure!(error)
    diagnostic = retain_clone_checkout_failure!(error)
    unless transient_clone_checkout_failure?(error)
      raise clone_checkout_terminal_error(error, diagnostic, "checkout failure is not safely retryable")
    end

    begin
      reconstruct_checkout_from!(diagnostic.fetch(:worktree))
    rescue StandardError => recovery_error
      FileUtils.rm_rf(path.to_s) if path.exist?
      raise clone_checkout_terminal_error(
        error,
        diagnostic,
        "the single local recovery attempt failed: #{recovery_error.class}: #{recovery_error.message}",
        cause: recovery_error
      )
    end

    notify("recovered clone checkout locally from retained objects at #{diagnostic.fetch(:worktree)}")
    record_clone_checkout_recovery!(
      "status" => "recovered",
      "expected_sha" => @clone_checkout_sha,
      "diagnostic_path" => diagnostic.fetch(:root).to_s
    )
  end

  def clone_checkout_failure?(error)
    error.clone_checkout_failed?
  end

  # Git's checkout wording is not read. A failure that is deterministic in
  # the tree (an invalid path, a filename collision) has no structured
  # signal; it is decided by attempting the one local reconstruction, which
  # fails the same way and ends in the terminal error. Only a filesystem that
  # refuses writes is known up front to make the attempt pointless.
  def transient_clone_checkout_failure?(_error)
    checkout_filesystem_state != :permission
  end

  # Writes a block-sized file beside the workspace and reports what the
  # filesystem answers with: :capacity (ENOSPC/EDQUOT), :permission
  # (EACCES/EPERM/EROFS) or :ok.
  def checkout_filesystem_state
    probe_dir = path.parent
    probe_dir = probe_dir.parent until probe_dir.exist? || probe_dir.root?
    probe = probe_dir.join(".syrus-write-probe-#{Process.pid}-#{SecureRandom.hex(4)}")
    File.open(probe.to_s, "wb") do |file|
      file.write("\0" * 4096)
      file.fsync
    end
    :ok
  rescue *CAPACITY_ERRNOS
    :capacity
  rescue *PERMISSION_ERRNOS
    :permission
  rescue SystemCallError
    :ok
  ensure
    FileUtils.rm_f(probe.to_s) if probe
  end

  def retain_clone_checkout_failure!(error)
    # Sanitize the clone before any diagnostic filesystem operation. The same
    # disk or permission failure that interrupted checkout may also prevent
    # scratch directory creation, and that failure must not strand an
    # authenticated origin in the live workspace.
    sanitize_retained_clone_origin!

    root = self.class.scratch_path_for(@workflow).join("clone-checkout-failures")
    FileUtils.mkdir_p(root)
    sequence = 1
    sequence += 1 while root.join("attempt-#{sequence}").exist?
    attempt = root.join("attempt-#{sequence}")
    FileUtils.mkdir(attempt)

    File.binwrite(attempt.join("clone-output.log"), error.output.to_s)
    File.write(attempt.join("metadata.json"), JSON.pretty_generate(
      workflow_id: @workflow.id,
      branch: clone_checkout_branch,
      expected_sha: @clone_checkout_sha,
      captured_at: Time.current.iso8601,
      command: [ "clone", "--branch", clone_checkout_branch, "--no-tags", @repository.remote_url, path.to_s ]
    ))
    worktree = attempt.join("worktree")
    FileUtils.mv(path.to_s, worktree.to_s)
    { root: attempt, worktree: worktree }
  rescue StandardError => diagnostic_error
    raise clone_checkout_terminal_error(
      error,
      { root: path, worktree: path },
      "could not safely retain the failed checkout: #{diagnostic_error.class}: #{diagnostic_error.message}",
      cause: diagnostic_error
    )
  end

  # A checkout failure can be caused by the same filesystem condition that
  # prevents git from rewriting .git/config. Keep the downloaded object
  # database for diagnosis, but fail closed by removing the config that holds
  # the authenticated clone URL. If even unlinking it is unsafe, discard only
  # this workflow's partial clone rather than retaining a credential.
  def sanitize_retained_clone_origin!
    @git.run("remote", "set-url", "origin", @repository.remote_url, chdir: path.to_s)
  rescue StandardError => scrub_error
    config = path.join(".git", "config")
    begin
      FileUtils.rm_f(config)
    rescue StandardError
      FileUtils.rm_rf(path)
      raise "could not remove credential-bearing clone config after #{scrub_error.class}"
    end
    return unless config.exist?

    FileUtils.rm_rf(path)
    raise "could not remove credential-bearing clone config after #{scrub_error.class}"
  end

  def reconstruct_checkout_from!(failed_worktree)
    expected_sha = @clone_checkout_sha.presence
    raise "the requested branch SHA was not recorded" unless expected_sha

    @git.run("cat-file", "-e", "#{expected_sha}^{commit}", chdir: failed_worktree.to_s)
    @git.run("fsck", "--connectivity-only", "--no-dangling", chdir: failed_worktree.to_s)
    FileUtils.mkdir_p(path)
    @git.run("init", chdir: path.to_s)
    @git.run("remote", "add", "origin", @repository.remote_url, chdir: path.to_s)
    @git.run("fetch", "--no-tags", failed_worktree.to_s, expected_sha, chdir: path.to_s, env: @env)
    @git.run("checkout", "-B", clone_checkout_branch, expected_sha, chdir: path.to_s)
    actual_sha = @git.run("rev-parse", "HEAD", chdir: path.to_s).strip
    raise "reconstructed HEAD #{actual_sha} does not match requested #{expected_sha}" unless actual_sha == expected_sha
  end

  def clone_checkout_terminal_error(original, diagnostic, reason, cause: nil)
    capacity = capacity_clone_checkout_failure?(cause)
    # Retained partial clones are diagnostics; on a full disk they are also
    # the problem. Keep the logs and metadata, drop the worktree, so repeated
    # attempts do not keep filling the disk they are waiting on.
    discard_retained_worktree!(diagnostic) if capacity
    record_clone_checkout_recovery!(
      "status" => capacity ? "capacity" : "failed",
      "reason" => reason,
      "expected_sha" => @clone_checkout_sha,
      "diagnostic_path" => diagnostic.fetch(:root).to_s
    )
    retained_output = if diagnostic.fetch(:worktree).exist?
      "Original checkout retained at #{diagnostic.fetch(:worktree)}; output retained at " \
        "#{diagnostic.fetch(:root).join('clone-output.log')}."
    else
      "The partial checkout was discarded because it could not be retained without credentials."
    end
    output = "#{original.output}\n\nSyrus clone-checkout recovery: #{reason}. #{retained_output}"
    GitRunner::GitError.new(original.command, original.exit_status, output)
  end

  # The Errno of the failed recovery step, else a write probe.
  def capacity_clone_checkout_failure?(cause)
    return true if CAPACITY_ERRNOS.any? { |errno| cause.is_a?(errno) }

    checkout_filesystem_state == :capacity
  end

  def discard_retained_worktree!(diagnostic)
    worktree = diagnostic.fetch(:worktree)
    return if worktree == path || !worktree.exist?

    FileUtils.rm_rf(worktree.to_s)
  rescue StandardError => error
    Rails.logger.warn("[WorkflowWorkspace] could not discard retained clone after a capacity failure: #{error.class}: #{error.message}")
  end

  def record_clone_checkout_recovery!(attributes)
    @workflow.set_artifact!(CLONE_CHECKOUT_RECOVERY_ARTIFACT, attributes.merge("recorded_at" => Time.current.iso8601))
  rescue StandardError => error
    Rails.logger.warn("[WorkflowWorkspace] could not record clone checkout recovery: #{error.class}: #{error.message}")
  end

  def refuse_exhausted_clone_checkout_recovery!
    recovery = @workflow.artifact(CLONE_CHECKOUT_RECOVERY_ARTIFACT)
    return unless recovery.is_a?(Hash) && recovery["status"] == "failed"

    reason = recovery["reason"].presence || "the recovery budget was exhausted"
    diagnostic_path = recovery["diagnostic_path"].presence || self.class.scratch_path_for(@workflow)
    raise GitRunner::GitError.new(
      [ "clone", "--branch", clone_checkout_branch, "origin", path.to_s ],
      128,
      "Syrus clone-checkout recovery previously failed: #{reason}. " \
        "No further clone was attempted; inspect retained diagnostics at #{diagnostic_path}."
    )
  end

  # Until pr_open pushes it, a new Job branch exists only in the workspace and
  # in the checkpoints this Workflow's own mutation Runs published. A Run
  # placed on a worker without the workspace lands here with no remote branch,
  # and creating the branch off the base tip looked like a fresh start to
  # every later Step: a production retry lost four implement rounds that way
  # when a visual review hopped workers, re-implemented a one-commit repair on
  # the bare parent, validated that, and pr_open found nothing to publish.
  #
  # Once a mutation has succeeded, rebuild from the durable ref holding its
  # head, or refuse to guess.
  def restore_durable_workflow_progress!
    recovery = WorkflowWorkspaceRecovery.new(workflow: @workflow, workspace: self, git: @git)
    return false unless recovery.mutated?

    point = recovery.mutation_recovery_point
    unless point
      raise WorkflowProgressUnavailable,
            "Workflow ##{@workflow.id} already produced work, but '#{@branch_name}' is not on #{@repository.slug} " \
            "and no published checkpoint or source snapshot holds its latest head; refusing to rebuild the " \
            "workspace from the base tip"
    end

    authenticated_git("git_workflow_fetch_progress") do |url|
      @git.run("fetch", "--no-tags", url, point.ref, chdir: path.to_s, env: @env)
    end
    @git.run("switch", "-C", @branch_name, "FETCH_HEAD", chdir: path.to_s)
    notify("rebuilt #{@branch_name} from #{point.ref} at #{point.sha.first(12)} (#{point.source}); the branch is not published yet")
    true
  end

  # Once a pull request exists, its published head is the source contract for
  # every later Workflow. The initial Workflow creates its branch from the
  # base, but a follow-up must never do that when GitHub no longer exposes the
  # branch: it would silently review or repair a different tree.
  # A fresh implementation retry deliberately skips the published branch
  # (skip_existing_branch_checkout) and rebuilds from the base, so it does not
  # require that branch. Requiring it anyway refused every implementation
  # retry on a Job with an open pull request at prepare.
  def published_job_branch_required?
    return false if skip_existing_branch_checkout?

    @job.pr_number.present? && @job.branch_name.present? && @branch_name == @job.branch_name
  end

  # Pins the exact parent head a stacked Job's workspace was prepared from, so
  # StackBaseFreshness can later tell whether the parent moved mid-run and
  # rebase only the child's own commits. Best-effort and first-write-wins.
  def record_stack_base_preparation!
    return unless StackBaseFreshness.applicable?(@job, base_branch)

    sha = @git.run("rev-parse", "origin/#{base_branch}", chdir: path.to_s).strip
    # An existing child branch (retry/follow-up) may predate a parent
    # force-push. Only a parent head the checked-out branch actually descends
    # from is its ancestry basis; otherwise record nothing so finalization
    # falls back to a plain rebase instead of `--onto` with a bogus basis.
    return unless head_descends_from?(sha)

    StackBaseFreshness.record_prepared!(@workflow, ref: base_branch, sha: sha)
  rescue StandardError => e
    notify("could not record stack base preparation: #{e.class}: #{e.message}")
  end

  def head_descends_from?(sha)
    @git.run("merge-base", "--is-ancestor", sha, "HEAD", chdir: path.to_s)
    true
  rescue GitRunner::GitError
    false
  end

  def validate_clone_checkout_branch!
    # A required branch is the workflow's declared source of truth. Prefer it
    # at clone time when it is already published so repositories that contain
    # only that branch (such as coworker workspaces) do not depend on a usable
    # default branch. When it is absent, keep cloning the ordinary base branch:
    # merge-train workflows may still restore the required tip from a
    # checkpoint after the clone.
    @clone_checkout_branch = @required_branch if @required_branch.present? && remote_branch_exists?(@required_branch)
    branch = clone_checkout_branch
    return if remote_branch_exists?(branch)
    return if remote_repo_empty?
    return recover_missing_direct_base_branch!(branch) if recoverable_missing_direct_base_branch?(branch)
    return recover_closed_stack_parent_base_branch!(branch) if closed_stack_parent_base_branch?(branch)

    raise_missing_remote_branch!(branch)
  end

  def remote_branch_exists?(branch)
    refs = authenticated_git("git_workflow_ls_remote_branch") do |url|
      @git.run(
        "ls-remote", "--heads", url,
        "refs/heads/#{branch}",
        chdir: path.dirname.to_s, env: @env
      )
    end
    sha = ls_remote_ref_sha(refs, "refs/heads/#{branch}")
    @clone_checkout_sha = sha if branch == clone_checkout_branch || @clone_checkout_branch.nil?
    sha.present?
  end

  def recoverable_missing_direct_base_branch?(branch)
    direct_retry_workspace? &&
      unpublished_direct_job? &&
      branch.present? &&
      branch.start_with?("syrus/") &&
      branch != @job.base_default_branch
  end

  def recover_missing_direct_base_branch!(branch)
    fallback = @job.base_default_branch
    @base_branch = fallback
    @workflow.set_artifact!(RebaseTarget::BASE_BRANCH_ARTIFACT, fallback)
    record_missing_branch_recovery!(
      kind: "missing_base_branch",
      missing_branch: branch,
      fallback_branch: fallback
    )
    notify("missing base branch #{branch.inspect} for unpublished #{@job.slug}; retrying from #{fallback.inspect}")
  end

  # A stacked Workflow pins its parent's branch as its base for its whole life
  # (JobStackResolver#pinned_base_artifacts). When that parent lands or closes
  # first, its branch is deleted, and every later Step that needs a fresh
  # clone failed as a non-retryable missing branch -- after the child had
  # already finished implementing and passed review. Its parent's work is on
  # the parent's own base now, so rebase onto where the Job would stack
  # today, and pin that for the rest of the Workflow as the original pin did.
  def closed_stack_parent_base_branch?(branch)
    return false if branch.blank? || branch != @workflow.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)

    parent_ids = [ @workflow.artifact("stack_parent_job_id"), @job.parent_job_id ].compact.map(&:to_i).uniq
    Job.where(id: parent_ids, repository_id: @repository.id, branch_name: branch).any? { |parent| !parent.open? }
  end

  def recover_closed_stack_parent_base_branch!(branch)
    fallback = RebaseTarget.branch_for(job: @job)
    return raise_missing_remote_branch!(branch) if fallback == branch

    @base_branch = fallback
    @workflow.set_artifact!(RebaseTarget::BASE_BRANCH_ARTIFACT, fallback)
    record_missing_branch_recovery!(
      kind: "closed_stack_parent_base_branch",
      missing_branch: branch,
      fallback_branch: fallback
    )
    notify("stack parent branch #{branch.inspect} for #{@job.slug} is gone because its Job closed; continuing on #{fallback.inspect}")
  end

  def recover_unpublished_direct_branch_if_missing!(remote_sha)
    return if remote_sha.present?
    return unless direct_retry_workspace?
    return unless unpublished_direct_job?
    return if @branch_name == initial_branch_name

    stale_branch = @branch_name
    @branch_name = initial_branch_name
    @workflow.set_artifact!(RebaseTarget::BRANCH_ARTIFACT, @branch_name)
    record_missing_branch_recovery!(
      kind: "missing_work_branch",
      missing_branch: stale_branch,
      fallback_branch: @branch_name
    )
    notify("missing unpublished direct branch #{stale_branch.inspect} for #{@job.slug}; using #{@branch_name.inspect}")
  end

  def direct_retry_workspace?
    @job.direct? && @workflow.trigger_kind.in?(%w[initial retry])
  end

  def unpublished_direct_job?
    @job.pr_number.blank? && @job.fork_review_pr_number.blank?
  end

  def record_missing_branch_recovery!(kind:, missing_branch:, fallback_branch:)
    @workflow.set_artifact!("missing_branch_recovery", {
      "kind" => kind,
      "missing_branch" => missing_branch,
      "fallback_branch" => fallback_branch,
      "recovered_at" => Time.current.iso8601
    })
  end

  def raise_missing_remote_branch!(branch)
    message = "remote branch #{branch} does not exist for #{@repository.slug}; non-retryable workspace setup failure"
    raise MissingRemoteBranch.new([ "ls-remote", "--heads", "origin", "refs/heads/#{branch}" ], 2, message,
                                  branch: branch, repository_slug: @repository.slug)
  end

  def authenticated_git(operation_type, &block)
    GithubAuthenticatedGit.run(repository: @repository, user: @job.user, git: @git, operation_type: operation_type, log: @log, &block)
  end

  def checkpoint_ref
    @recovery_checkpoint_ref.presence || @workflow.artifact("checkpoint_ref").presence
  end

  def checkout_checkpoint_ref!
    authenticated_git("git_workflow_fetch_checkpoint") do |url|
      @git.run("fetch", url, checkpoint_ref, chdir: path.to_s, env: @env)
    end
    # The clone may already have the destination branch checked out. Git
    # refuses to fetch directly into a checked-out branch, so move it to the
    # fetched checkpoint only after the object is available locally.
    @git.run("switch", "-C", @branch_name, "FETCH_HEAD", chdir: path.to_s)
  end

  # Distinguishes a genuinely empty/uninitialized remote (zero branches —
  # a freshly created GitHub repo whose auto-init commit hasn't landed
  # yet, or auto-init disabled) from every other clone failure (a
  # misconfigured `default_branch`, auth failure, network error, etc.),
  # which must keep failing loudly rather than being silently papered over.
  def remote_repo_empty?
    refs = authenticated_git("git_workflow_check_empty_remote") do |url|
      @git.run("ls-remote", "--heads", url, chdir: path.dirname.to_s, env: @env)
    end
    refs.to_s.lines.none? { |line| parse_ls_remote_ref_line(line, head_ref_only: true) }
  rescue GitRunner::GitError
    false
  end

  # Clone the empty repo, create the configured branch locally with a
  # minimal initial commit (mirrors what GitHub's own "Initialize this
  # repository with a README" does on repo creation), and push it so
  # every downstream step (base_ref, PR opening, checkout_main_sha!,
  # etc.) has a real base to work from.
  def initialize_empty_remote!
    FileUtils.rm_rf(path.to_s) if path.exist?
    @git.run("clone", "--no-tags", authenticated_url, path.to_s, env: @env)
    @git.run("checkout", "-b", clone_checkout_branch, chdir: path.to_s)
    configure_git_author
    @git.run("commit", "--allow-empty", "-m", "Initial commit", chdir: path.to_s)

    authenticated_git("git_workflow_push_empty_remote_init") do |url|
      @git.run("push", url, "HEAD:refs/heads/#{clone_checkout_branch}", chdir: path.to_s, env: @env)
    end
  end

  def notify(message)
    Rails.logger.info("[WorkflowWorkspace] #{message}")
    @log&.call(message, kind: "system")
  end

  # `git clone` refuses a destination that exists and is non-empty, and the
  # directory can be there even though setup took the "does not exist" branch:
  # a previous attempt on this same workflow that died mid-clone leaves debris
  # behind, and every retry then fails on its own leftovers rather than on the
  # original fault. That loop is self-perpetuating -- each attempt re-arms it --
  # and it blocked production for hours.
  #
  # The path is namespaced by workflow id, so anything in it is ours. Reclaiming
  # it is gated by the same rule that guards recloning a broken checkout: safe
  # while only deterministic setup has succeeded, refused once an agentic step
  # may have produced commits that exist nowhere else.
  def reclaim_partial_clone!
    return unless path.exist?
    return if debris.empty?

    message = "workflow workspace at #{path} already exists and is not empty"
    unless safe_to_reclone_existing_workspace?
      raise GitRunner::GitError.new([ "clone", path.to_s ], 128, "#{message}; refusing to discard possible agent work")
    end

    notify("#{message}; reclaiming it before clone")
    FileUtils.rm_rf(path)
  end

  # Anything at all in the workspace is debris before a clone.
  #
  # This used to exclude the lock sentinel, back when the lock lived inside the
  # directory it guarded and its presence was normal. The lock moved to
  # workflows/.locks/<id>.lock, so an in-workspace `.workspace.lock` is now
  # always a leftover from before that change -- and excluding it meant
  # reclaim found "no debris", returned, and let the clone fail on the very
  # directory it was supposed to clear.
  def debris
    return [] unless path.exist?

    path.children
  end

  def recover_invalid_checkout_if_safe!
    return if valid_head?

    message = "existing workflow workspace at #{path} has no valid HEAD"
    unless safe_to_reclone_existing_workspace?
      raise RecloneRefused.new(
        [ "rev-parse", "--verify", "HEAD" ],
        128,
        "#{message}; refusing to discard possible agent work",
        workflow_trigger_kind: @workflow.trigger_kind,
        workspace_path: path
      )
    end
    if path.join(".git").directory? && local_source_path.blank?
      validate_clone_checkout_branch!
      interrupted = GitRunner::GitError.new(
        [ "clone", "--branch", clone_checkout_branch, "origin", path.to_s ],
        128,
        "Resource temporarily unavailable after object transfer; worker restarted before checkout completed. " \
          "Clone succeeded, but checkout failed."
      )
      recover_clone_checkout_failure!(interrupted)
      finish_remote_clone_checkout!
      return
    end

    recovery_ref = published_workspace_recovery_ref
    @recovery_checkpoint_ref = recovery_ref if recovery_ref.present?
    notify("#{message}; recloning#{recovery_ref.present? ? " from #{recovery_ref}" : ""}")
    FileUtils.rm_rf(path)
    clone_and_checkout
  ensure
    @recovery_checkpoint_ref = nil
  end

  def valid_head?
    @git.run("rev-parse", "--verify", "HEAD", chdir: path.to_s)
    true
  rescue GitRunner::GitError
    false
  end

  def safe_to_reclone_existing_workspace?
    succeeded_steps = @workflow.steps.where(state: "succeeded")
    return true if succeeded_steps.none?

    return true if required_branch_restorable?
    return true if published_workspace_recovery_ref.present?

    # A broken checkout with no valid HEAD cannot preserve meaningful git state.
    # Reclone when only deterministic/read-only setup has succeeded; keep
    # failing loudly if a prior agentic step may have produced unpushed commits.
    succeeded_steps.where(kind: Step::AGENTIC_KINDS).none?
  end

  def published_workspace_recovery_ref
    return @published_workspace_recovery_ref if defined?(@published_workspace_recovery_ref)

    @published_workspace_recovery_ref = [
      restorable_source_snapshot,
      restorable_run_checkpoint
    ].compact.max_by { |candidate| [ candidate.fetch(:published_at), candidate.fetch(:id) ] }&.fetch(:ref)
  end

  def restorable_source_snapshot
    snapshot = WorkflowSourceSnapshots.current_for(@workflow)
    return nil unless snapshot
    return nil unless remote_ref_sha(snapshot.source_ref) == snapshot.source_sha

    { ref: snapshot.source_ref, published_at: snapshot.published_at, id: snapshot.id }
  rescue GitRunner::GitError
    nil
  end

  def restorable_run_checkpoint
    checkpoint = RunCheckpoint.published
      .where(workflow_id: @workflow.id)
      .recent
      .detect { |checkpoint| remote_ref_sha(checkpoint.remote_ref) == checkpoint.commit_sha }
    return nil unless checkpoint

    { ref: checkpoint.remote_ref, published_at: checkpoint.published_at, id: checkpoint.id }
  rescue GitRunner::GitError
    nil
  end

  def undurable_successful_mutation_run
    Run.joins(:step)
      .where(steps: { workflow_id: @workflow.id, kind: RunCheckpointPublisher::MUTATION_STEP_KINDS })
      .where(state: "succeeded").where.not(head_sha: [ nil, "" ])
      .detect do |run|
        !run.run_checkpoint&.published? &&
          !durable_workflow_branch_descends_from?(run.head_sha) &&
          !durable_source_snapshot_descends_from?(run.head_sha)
      end
  end

  def durable_workflow_branch_descends_from?(expected_sha)
    branch = @workflow.job.branch_name.to_s
    return false if branch.blank?

    remote_sha = remote_ref_sha("refs/heads/#{branch}")
    return false if remote_sha.blank?

    @git.run("merge-base", "--is-ancestor", expected_sha, remote_sha, chdir: path.to_s)
    true
  rescue GitRunner::GitError
    false
  end

  def durable_source_snapshot_descends_from?(expected_sha)
    snapshot = WorkflowSourceSnapshots.current_for(@workflow)
    return false unless snapshot&.tree_sha.present?
    return false unless remote_ref_sha(snapshot.source_ref) == snapshot.source_sha

    @git.run("merge-base", "--is-ancestor", expected_sha, snapshot.source_sha, chdir: path.to_s)
    @git.run("rev-parse", "#{snapshot.source_sha}^{tree}", chdir: path.to_s).strip == snapshot.tree_sha
  rescue GitRunner::GitError
    false
  end

  def required_branch_restorable?
    return false if @required_branch.blank?

    expected_sha = required_branch_expected_sha
    return remote_branch_exists?(@required_branch) if expected_sha.blank?

    remote_branch_sha(@required_branch) == expected_sha ||
      required_branch_checkpoint_for(expected_sha).present?
  rescue GitRunner::GitError
    false
  end

  def ensure_required_branch_tip!
    expected_sha = required_branch_expected_sha
    return if expected_sha.blank?
    return if head_sha == expected_sha

    restore_required_branch_expected_sha!(expected_sha)
  end

  def required_branch_expected_sha
    return @required_branch_expected_sha if defined?(@required_branch_expected_sha)

    @required_branch_expected_sha = required_branch_merge_train&.integration_sha.presence
  end

  def required_branch_merge_train
    return @required_branch_merge_train if defined?(@required_branch_merge_train)

    train_id = @workflow.artifact("merge_train_id").presence
    @required_branch_merge_train = train_id ? MergeTrain.find_by(id: train_id) : nil
  end

  # The branch itself is the first durable copy of the expected commit. A
  # workspace rebuilt on another worker has the branch name but not
  # necessarily the integration commit a later push put on it, so fetch it
  # before concluding the commit is unavailable -- the same availability
  # required_branch_restorable? already counts.
  def restore_required_branch_expected_sha!(expected_sha)
    fetch_durable_ref("refs/heads/#{@required_branch}") unless git_object_present?(expected_sha)

    if git_object_present?(expected_sha)
      @git.run("checkout", "-B", @required_branch, expected_sha, chdir: path.to_s)
      return
    end

    checkpoint = required_branch_checkpoint_for(expected_sha)
    if checkpoint
      authenticated_git("git_workflow_fetch_required_branch_checkpoint") do |url|
        @git.run("fetch", url, checkpoint.remote_ref, chdir: path.to_s, env: @env)
      end
      @git.run("checkout", "-B", @required_branch, "FETCH_HEAD", chdir: path.to_s)
      return
    end

    raise RequiredBranchUnavailable.new(
      "workspace for Workflow ##{@workflow.id} requires '#{@required_branch}' " \
      "at #{expected_sha}, but that commit is not available from the branch or a checkpoint",
      problem_code: :required_commit_unavailable,
      evidence: { branch: @required_branch, expected_sha: expected_sha }
    )
  end

  def git_object_present?(revision)
    @git.run("cat-file", "-e", "#{revision}^{commit}", chdir: path.to_s)
    true
  rescue GitRunner::GitError
    false
  end

  def head_sha
    @git.run("rev-parse", "HEAD", chdir: path.to_s).strip
  rescue GitRunner::GitError
    nil
  end

  def required_branch_checkpoint_for(expected_sha)
    @required_branch_checkpoints ||= {}
    return @required_branch_checkpoints[expected_sha] if @required_branch_checkpoints.key?(expected_sha)

    checkpoint = RunCheckpoint.published
      .where(workflow_id: @workflow.id, commit_sha: expected_sha)
      .recent
      .detect { |candidate| remote_ref_sha(candidate.remote_ref) == expected_sha }

    @required_branch_checkpoints[expected_sha] = checkpoint
  end

  def remote_branch_sha(branch)
    remote_ref_sha("refs/heads/#{branch}")
  end

  def remote_ref_sha(ref)
    output = authenticated_git("git_workflow_ls_remote_ref") do |url|
      @git.run("ls-remote", url, ref, chdir: path.dirname.to_s, env: @env)
    end
    ls_remote_ref_sha(output, ref)
  end

  def ls_remote_ref_sha(output, ref)
    output.to_s.each_line do |line|
      parsed = parse_ls_remote_ref_line(line, ref: ref)
      return parsed.fetch(:sha) if parsed
    end

    nil
  end

  def parse_ls_remote_ref_line(line, ref: nil, head_ref_only: false)
    fields = line.to_s.strip.split(/\s+/)
    return nil unless fields.length == 2

    sha, line_ref = fields
    return nil unless sha.match?(LS_REMOTE_OBJECT_ID_PATTERN)
    return nil if ref.present? && line_ref != ref
    return nil if head_ref_only && !line_ref.start_with?("refs/heads/")

    { sha: sha, ref: line_ref }
  end

  # For main_grader workflows: detach HEAD at the exact SHA that was
  # polled so graders run against a reproducible snapshot regardless
  # of what lands on main between clone and execution.
  def checkout_main_sha!
    return unless @job.main_grader?

    sha = @workflow.artifact("main_sha")
    return if sha.blank?

    ensure_commit_available!(sha)
    @git.run("checkout", sha, chdir: path.to_s)
  end

  # For continuous-deploy anchor Jobs (MaybeDeployJob): detach HEAD at the
  # exact default-branch SHA that was resolved when the deploy was
  # triggered, so the deploy command runs against that commit even if the
  # default branch advances again before this workspace clones.
  def checkout_deploy_sha!
    return unless @job.deploy_job?

    sha = @workflow.artifact("deploy_sha")
    return if sha.blank?

    ensure_commit_available!(sha)
    @git.run("checkout", sha, chdir: path.to_s)
  end

  # A clone sourced from the mirror can land on a slightly older commit than
  # a SHA Syrus pinned earlier (main_sha/deploy_sha/landed_sha): the mirror's
  # own background sync trails real time by design. When the pinned commit
  # isn't in the workspace yet, fetch exactly that commit from GitHub --
  # never from the mirror, whose bare repos don't allow fetching an
  # unadvertised (non-tip) object -- rather than silently checking out
  # whatever the mirror happened to have. A commit that still can't be found
  # afterwards (a bad SHA, not staleness) is left for the checkout below to
  # fail on with its own clear git error.
  def ensure_commit_available!(sha)
    return if git_object_present?(sha)

    authenticated_git("git_workflow_fetch_missing_commit") do |url|
      @git.run("fetch", "--no-tags", url, sha, chdir: path.to_s, env: @env)
    end
  rescue GitRunner::GitError
    nil
  end

  # For external_pr jobs: fetch the exact PR commit via GitHub's
  # refs/pull/<number>/head ref. Works for both same-repo PRs and fork PRs
  # without needing to know the fork's remote URL.
  #
  # Same-repo PRs: fetches to a local branch named @branch_name so the push
  # step can later push fixes back to the PR's head branch on origin.
  # Fork PRs: checks out in detached HEAD — graders run read-only and no push
  # is attempted; the workflow posts a review comment instead.
  def checkout_external_pr!
    pr_number = @job.external_pr_number
    head_repo = @workflow.artifact("external_pr_head_repo")
    head_ref = @workflow.artifact("external_pr_head_ref")
    pr_ref = if head_repo == @repository.slug && head_ref.present?
      "refs/heads/#{head_ref}"
    else
      "refs/pull/#{pr_number}/head"
    end
    @git.run(
      "fetch", "--no-tags", authenticated_url,
      "+#{pr_ref}:refs/heads/#{@branch_name}",
      chdir: path.to_s, env: @env
    )
    @git.run("switch", "--", @branch_name, chdir: path.to_s)
  end

  def base_on_upstream_default?
    @job.base_on_upstream_default?
  end

  # Branch checked out from origin (the fork) at clone time. For fork→upstream
  # jobs the work branch is re-based off the upstream tip afterwards, so clone
  # the fork's own default here (guaranteed to exist even when it differs from
  # the upstream's default branch name).
  def clone_checkout_branch
    return @clone_checkout_branch if @clone_checkout_branch.present?
    return default_branch_snapshot_branch if default_branch_snapshot?
    return @repository.default_branch if commit_sha_revision? || base_on_upstream_default?

    base_branch
  end

  def default_branch_snapshot?
    @job.main_grader? || @job.deploy_job?
  end

  def default_branch_snapshot_branch
    @workflow.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT).presence || @repository.default_branch
  end

  # A closed, landed Job's PR branch is typically deleted right after
  # merge (same problem PreviewWorkspace's `:commit_sha` revision mode
  # already solves — see `checkout_commit_sha!` there). Scoped narrowly to
  # `deploy` Workflows: every other trigger_kind targets an open/approved
  # Job with a live branch today, so their setup must not change.
  def commit_sha_revision?
    @workflow.trigger_kind == "deploy" && @job.closed? && @job.landed_sha.present?
  end

  def base_revision?
    @workflow.trigger_kind == "visual_diff"
  end

  def checkout_base_revision!
    fetch_upstream_base! if base_on_upstream_default?
    base_sha = @git.run("merge-base", base_ref, "HEAD", chdir: path.to_s).strip
    @git.run("checkout", base_sha, chdir: path.to_s)
  end

  # The default-branch clone above is non-shallow, so a merge commit that
  # already landed on that branch is normally present locally without an
  # extra fetch -- ensure_commit_available! only does one when the clone
  # came from a mirror whose sync trails the exact commit Syrus pinned.
  def checkout_commit_sha!
    ensure_commit_available!(@job.landed_sha)
    @git.run("checkout", @job.landed_sha, chdir: path.to_s)
  end

  # Fetch the in-instance upstream's default branch into a remote-tracking ref
  # (`upstream/<default>`) so the work branch bases off it and diffs reference
  # it. Anonymous fetch — private-upstream credentials are intentionally out of
  # scope for now.
  def fetch_upstream_base!
    upstream = @job.base_repository
    branch = upstream.default_branch
    @git.run("remote", "add", "upstream", upstream.remote_url, chdir: path.to_s)
    @git.run(
      "fetch", "--no-tags", "upstream",
      "+refs/heads/#{branch}:refs/remotes/upstream/#{branch}",
      chdir: path.to_s, env: @env
    )
  end

  def clone_local_source
    source = Pathname.new(local_source_path).expand_path
    raise "local source path does not exist: #{source}" unless source.exist?
    source_branch = @workflow.artifact("local_source_branch").presence || @repository.default_branch

    @git.run(
      "clone",
      "--branch", source_branch,
      "--no-tags", source.to_s, path.to_s,
      env: @env
    )
    if source_branch == @branch_name
      @git.run("switch", "--", @branch_name, chdir: path.to_s)
    else
      @git.run("checkout", "-b", @branch_name, chdir: path.to_s)
    end
  end

  def skip_existing_branch_checkout?
    @workflow.artifact("skip_existing_branch_checkout") == true
  end

  # Workspace exists from a prior Run, typically a retry-within-step
  # after a crash. The working tree may be dirty (uncommitted edits
  # the prior agent had in flight). Restore tracked files to HEAD
  # and remove untracked ones so the new Run sees a known starting
  # point. Committed work survives.
  def ensure_clean_working_tree
    return if git_operation_in_progress?

    status = @git.run("status", "--porcelain", chdir: path.to_s)
    return if status.strip.empty?
    # `git restore .` errors when there are no tracked-modified
    # paths (e.g. dirt is purely untracked files). Tolerate that —
    # `git clean` handles untracked.
    begin
      @git.run("restore", ".", chdir: path.to_s)
    rescue GitRunner::GitError
      nil
    end
    @git.run("clean", "-fd", chdir: path.to_s)
  end

  def configure_git_author
    @git.configure_author(BotIdentity.for(@job), chdir: path.to_s)
  end

  def ensure_exclude_entry
    GitInfoExclude.ensure_entry!(path, EXCLUDE_ENTRY)
    GitInfoExclude.ensure_entry!(path, LOCK_SENTINEL)
  end
end
