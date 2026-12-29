require "fileutils"
require "find"
require "open3"

# Persistent per-ChatSession workspace used by top-level chat inspection.
# Unlike WorkflowWorkspace, this workspace is long-lived and is not reset
# between turns. Repositories are cloned lazily under the session root.
class ChatWorkspace
  FileBytesResult = Data.define(:status, :bytes)
  # A jailed snapshot of one HTML file and the assets beneath its directory.
  # files maps a path relative to `root` to its bytes; skipped lists what was
  # left out (path + reason) so the viewer can say why an asset is missing.
  PreviewBundleResult = Data.define(:status, :root, :entry, :revision, :files, :skipped, :truncated)
  include WorkspaceGitTransportPreference

  class ResetRefused < StandardError
    attr_reader :status

    def initialize(message, status:)
      @status = status
      super(message)
    end
  end

  class GitOutputTooLarge < StandardError; end

  CLONE_DEPTH = 50
  EXCLUDE_ENTRY = ".syrus/".freeze
  # Remote tag ref that safely backs up a reclaimed coding checkout's
  # committed and uncommitted work when the checkout is based on the default
  # branch (see reclaim/restore below). Deterministic per chat, so its
  # existence on the remote — not a DB column — is the source of truth.
  CODING_WIP_TAG_PREFIX = "syrus-wip/chat-".freeze
  # A Coding-Mode checkout (writable full clone + installed deps, ~1-2 GB) is
  # reclaimed after this much inactivity; resume re-materializes it
  # transparently from the pushed branch (+ WIP tag).
  RECLAIM_IDLE_CODING_AFTER = 48.hours
  EXCLUDED_DIR_NAMES = %w[.git .syrus node_modules].to_set.freeze
  MAX_FILE_BYTES = 500.kilobytes
  # HTML previews carry real assets, so they get their own (still bounded) caps.
  PREVIEW_MAX_FILES = 200
  PREVIEW_MAX_FILE_BYTES = 2.megabytes
  PREVIEW_MAX_IGNORE_FILES = 64
  PREVIEW_MAX_IGNORE_BYTES = 1.megabyte
  PREVIEW_MAX_TOTAL_BYTES = 8.megabytes
  PREVIEW_HTML_EXTENSIONS = %w[.html .htm].freeze
  # Never bundled, even when committed: credential-shaped file names.
  PREVIEW_SECRET_NAME = /\A(?:\.env.*|\.npmrc|\.netrc|\.pgpass|id_(?:rsa|dsa|ecdsa|ed25519).*|.*\.(?:pem|key|p12|pfx|keystore|jks|kdbx)|credentials(?:\..*)?|secrets?(?:\..*)?|.*\.secrets?)\z/i
  MAX_GIT_FILE_LIST_BYTES = 16.megabytes
  MAX_GIT_DIFF_BYTES = 64.megabytes
  MAX_COMMIT_MESSAGE_BYTES = 300
  COMMIT_SHA_PATTERN = /\A[0-9a-fA-F]{7,40}\z/

  # Maintenance-sweep pacing: each retained Coding-Mode checkout can be a
  # multi-gigabyte tree, and reclaiming/sizing one means a `du -sk` treewalk
  # plus, for a live reclaim, a git backup and an `rm -rf`. Run on the same
  # worker process as live chat turns and dependency installs, an unbounded
  # back-to-back sweep across many checkouts can saturate the shared local
  # disk long enough to stall unrelated small writes elsewhere in the pod
  # (e.g. an agent home config write). Cap how many heavy per-checkout
  # operations one sweep tick performs and pause between them; anything left
  # over is picked up on the next scheduled tick.
  MAINTENANCE_SWEEP_BATCH_LIMIT = 20
  MAINTENANCE_SWEEP_PACE = 0.05

  def self.data_root
    Pathname.new(ENV["SYRUS_DATA_ROOT"] || File.expand_path("~/.syrus"))
  end

  def self.path_for(chat_session)
    return Pathname.new(chat_session.workspace_path) if chat_session.workspace_path.present?

    workspace_root_for_id(chat_session.id)
  end

  def self.workspace_root_for_id(chat_session_id)
    data_root.join("chat-workspaces", chat_session_id.to_s)
  end

  def self.repo_path_for(chat_session, repository)
    path_for(chat_session).join("repositories", repository.owner, repository.name)
  end

  def self.runtime_checkout_path_for(chat_session, repository, ownership_scope: nil)
    path = path_for(chat_session).join("runtime-checkouts")
    path = path.join("jobs", ownership_scope.id.to_s) if ownership_scope.is_a?(Job)
    path.join(repository.owner, repository.name)
  end

  # The checkout a runtime session (dev server, browser preview) runs in.
  # Runtimes install dependencies and write build output into their
  # workspace, so a read-only coworker product checkout gets a writable
  # scratch clone of its current HEAD. The clone's origin is the read-only
  # checkout, so nothing written there can be pushed back.
  def self.runtime_workspace_for!(chat_session, repository, ownership_scope: nil)
    new(chat_session).runtime_workspace_for!(repository, ownership_scope: ownership_scope)
  end

  def self.runtime_workspace_path_for(chat_session, repository, ownership_scope: nil)
    new(chat_session).runtime_workspace_path_for(repository, ownership_scope: ownership_scope)
  end

  def self.refresh_runtime_source!(chat_session, repository, ownership_scope: nil)
    new(chat_session).refresh_runtime_source!(repository, ownership_scope: ownership_scope)
  end

  def self.agent_home_for(chat_session, provider)
    agent_homes_root_for_id(chat_session.id).join(provider.to_s)
  end

  # Parent directory holding every provider agent home for one chat
  # (Codex session transcripts, auth.json, Claude settings, ...).
  def self.agent_homes_root_for_id(chat_session_id)
    data_root.join("agent_homes", "chats", chat_session_id.to_s)
  end

  def self.ensure_root!(chat_session)
    new(chat_session).ensure_root!
  end

  def self.attach_repository!(chat_session, repository)
    new(chat_session).attach_repository!(repository)
  end

  # A chat attachment is durable, but its checkout is worker-local. Runtime
  # tools can therefore arrive on a worker that has the attachment record but
  # not the repository directory yet (notably one-off coworker workflows).
  # Materialize through the same attachment path chat turns use, serialized
  # per chat/repository so concurrent runtime starts cannot race two clones.
  def self.materialize_repository!(chat_session, repository)
    authorized_ids = chat_session.attached_repositories.ids
    authorized_ids << chat_session.repository_id if chat_session.repository_id
    unless authorized_ids.include?(repository.id)
      raise ArgumentError, "repository is not attached to this chat"
    end

    path = repo_path_for(chat_session, repository)
    return path if path.join(".git").directory?

    lock_path = path_for(chat_session).join(".locks", "repository-#{repository.id}.lock")
    FileUtils.mkdir_p(lock_path.dirname.to_s)
    File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      return path if path.join(".git").directory?

      attach_repository!(chat_session, repository)
    ensure
      lock.flock(File::LOCK_UN)
    end
  end

  def self.protect_repository_read_only!(chat_session, repository)
    protect_path_read_only!(repo_path_for(chat_session, repository))
  end

  def self.protect_path_read_only!(path)
    new(nil).send(:protect_checkout_read_only!, Pathname(path))
  end

  def self.make_path_writable!(path)
    new(nil).send(:make_checkout_writable!, Pathname(path))
  end

  def self.rm_rf!(path)
    make_path_writable!(path)
    FileUtils.rm_rf(path.to_s)
  end

  # Sets up the writable coding checkout for Coding Mode. Idempotent: if a
  # restore/source ref is already recorded in coding_checkout_branch, this is a
  # no-op while the checkout remains on disk. New standalone chat-authored work
  # stays on the repository default branch; immutable handoff branches are
  # created later by CodingHandoffCapture. Existing Job work can still record a
  # Job branch via ensure_job_branch_checkout!.
  def self.ensure_coding_checkout!(chat_session, repository)
    new(chat_session).ensure_coding_checkout!(repository)
  end

  # Git reads authentication at push time. Refresh the same owner's credential
  # without installing a token in the agent-readable checkout or its remote.
  def self.refresh_push_credentials!(repository)
    user = repository.user.reload
    installation = GithubClient.active_installation_for(repository:, user:)
    installation&.renew_push_token!
    GithubClient.for(repository:, user:).repository_info(repository.slug)
    true
  end

  def self.refresh_relay_credentials!(chat_session, repository)
    new(chat_session).refresh_relay_credentials!(repository)
  end

  # Returns true if the coding checkout path has uncommitted changes.
  # Uses git status --porcelain; returns false on any error (e.g. checkout
  # not yet initialized).
  def self.uncommitted_changes?(path)
    return false unless Pathname.new(path.to_s).join(".git").directory?

    GitRunner.new.run("status", "--porcelain", chdir: path.to_s).strip.present?
  rescue StandardError
    false
  end

  def self.rebase_in_progress?(path)
    git_dir = Pathname.new(path).join(".git")
    git_dir.join("rebase-merge").directory? || git_dir.join("rebase-apply").directory?
  end

  def self.coding_checkout_snapshot(chat_session, repository)
    path = repo_path_for(chat_session, repository)
    git_dir = path.join(".git")
    {
      path: path,
      exists: git_dir.directory?,
      configured_branch: chat_session.coding_checkout_branch,
      current_branch: git_value(path, "branch", "--show-current"),
      head_sha: git_value(path, "rev-parse", "--short=12", "HEAD"),
      full_head_sha: git_value(path, "rev-parse", "HEAD"),
      default_branch: repository.default_branch,
      prepare_status: chat_session.coding_checkout_prepare_status,
      prepare_started_at: chat_session.coding_checkout_prepare_started_at,
      prepare_finished_at: chat_session.coding_checkout_prepare_finished_at,
      prepare_failure: chat_session.coding_checkout_prepare_failure
    }
  end

  def self.coding_reset_status(chat_session, repository)
    new(chat_session).coding_reset_status(repository)
  end

  def self.git_value(path, *args)
    return nil unless path.join(".git").directory?

    GitRunner.new.run(*args, chdir: path.to_s).strip.presence
  rescue StandardError
    nil
  end

  # Discards the coding checkout. For standalone Coding Mode this is usually a
  # default-branch checkout, so there is no chat branch to delete; for existing
  # Job branches we only delete non-default refs. Clears coding_checkout_branch
  # and coding_checkout_uncommitted on the session.
  def self.cancel_coding_checkout!(chat_session, repository)
    new(chat_session).cancel_coding_checkout!(repository)
  end

  # Sets up a writable coding checkout on an existing Job branch.
  # Idempotent: if coding_checkout_branch is already set to branch_name,
  # returns immediately. On first call, removes any existing checkout and
  # replaces it with a full clone checked out at the existing Job branch.
  def self.ensure_job_branch_checkout!(chat_session, repository, branch_name)
    new(chat_session).ensure_job_branch_checkout!(repository, branch_name)
  end

  def self.ensure_branch_checkout!(chat_session, repository, branch_name, preserve_local_commits: false)
    new(chat_session).ensure_branch_checkout!(repository, branch_name, preserve_local_commits: preserve_local_commits)
  end

  # Returns { files: ["path/to/file", ...], checkout_branch: "..." }
  # for the coding checkout. Files are sorted and exclude .git, .syrus,
  # and node_modules trees. Returns nil if the checkout does not exist.
  def self.file_tree(chat_session, repository, ref: nil)
    new(chat_session).file_tree(repository, ref: ref)
  end

  # Returns { content: "...", binary: false, too_large: false } or
  # { content: nil, binary: true } / { content: nil, too_large: true, size: N }.
  # relative_path is validated to stay within the checkout directory.
  # Returns nil if the file or checkout does not exist.
  def self.file_content(chat_session, repository, relative_path, ref: nil)
    new(chat_session).file_content(repository, relative_path, ref: ref)
  end

  def self.file_bytes(chat_session, repository, relative_path, ref: nil)
    new(chat_session).file_bytes(repository, relative_path, ref: ref)
  end

  def self.file_bytes_result(chat_session, repository, relative_path, ref: nil)
    new(chat_session).file_bytes_result(repository, relative_path, ref: ref)
  end

  # Snapshot of an HTML file and the assets under its directory (the derived
  # preview root), bound to one immutable commit when `ref` is given or to the
  # live checkout otherwise. See #html_preview_bundle.
  def self.html_preview_bundle(chat_session, repository, relative_path, ref: nil)
    new(chat_session).html_preview_bundle(repository, relative_path, ref: ref)
  end

  # Returns the unified diff for the coding checkout.
  # mode :cumulative => git diff origin/<default>  (all changes vs remote base)
  # mode :turn       => git diff HEAD              (uncommitted changes only)
  # Returns "" on any error or if the checkout does not exist.
  def self.coding_diff(chat_session, repository, mode: :cumulative, ref: nil)
    new(chat_session).coding_diff(repository, mode: mode, ref: ref)
  end

  # Returns up to 50 recent commits on the coding checkout branch.
  def self.coding_commits(chat_session, repository)
    new(chat_session).coding_commits(repository)
  end

  # Removes the workspace directory AND the per-chat agent homes.
  # Agent homes live outside the workspace dir (Codex transcripts,
  # auth.json), so pruning only the workspace would leak them forever.
  def self.destroy!(chat_session)
    remove_artifacts_for_id!(chat_session.id, recorded_workspace_path: chat_session.workspace_path)
  end

  # Filesystem cleanup for a chat that may no longer have a DB row.
  # Every path is re-derived from the integer chat id via the path
  # helpers above — never taken raw from a client. A recorded
  # workspace_path (captured off the row before destroy) is honored
  # only when it resolves inside SYRUS_DATA_ROOT and is not the data
  # root itself; anything else is ignored rather than rm_rf'd.
  def self.remove_artifacts_for_id!(chat_session_id, recorded_workspace_path: nil)
    id = Integer(chat_session_id)
    raise ArgumentError, "chat_session_id must be positive" unless id.positive?

    paths = [ workspace_root_for_id(id), agent_homes_root_for_id(id) ]
    paths << recorded_workspace_path if recorded_workspace_path.present?

    paths.filter_map { |path| safe_data_root_path(path) }
         .uniq
         .each { |path| low_priority_rm_rf!(path) }
  end

  # nil unless the candidate is an absolute path strictly inside
  # SYRUS_DATA_ROOT (never the root itself, never `/`).
  def self.safe_data_root_path(path)
    return nil if path.blank?

    candidate = Pathname.new(path.to_s)
    return nil unless candidate.absolute?

    Syrus::PathJail.resolve!(data_root, candidate)
  rescue Syrus::PathJail::PathEscape
    nil
  end

  # Fully destroys idle chat workspaces (workspace dir + agent homes) and
  # resets the session. Skips Coding-Mode checkouts: those hold committable
  # work and are reclaimed (with a git backup) by reclaim_idle_coding_checkouts!
  # instead of being blindly deleted. destroy! can issue several
  # low_priority_rm_rf! subprocess calls per session (workspace dir + agent
  # home dir), so this is bounded and paced the same as the other maintenance
  # sweep methods (see MAINTENANCE_SWEEP_BATCH_LIMIT/_PACE).
  def self.prune_idle!(older_than:)
    cutoff = older_than.ago
    n = 0

    ChatSession.where.not(workspace_path: nil)
               .where(coding_checkout_branch: nil)
               .where("COALESCE(last_message_at, updated_at) < ?", cutoff)
               .find_each do |chat_session|
      break if n >= MAINTENANCE_SWEEP_BATCH_LIMIT

      destroy!(chat_session)
      chat_session.update_columns(workspace_path: nil, updated_at: Time.current)
      n += 1
      sleep(MAINTENANCE_SWEEP_PACE)
    end

    n
  end

  # Reclaims Coding-Mode checkouts idle longer than `older_than`, backing up
  # any un-pushed / uncommitted work to the remote first. Returns bytes freed.
  # Bounded to MAINTENANCE_SWEEP_BATCH_LIMIT actual reclaims per call, paced
  # with a short sleep between each, so a sweep with many idle checkouts on
  # this node doesn't burst-saturate the shared local disk (see
  # MAINTENANCE_SWEEP_BATCH_LIMIT). A no-op skip (checkout lives on a
  # different node) costs no I/O and isn't paced or counted against the cap.
  def self.reclaim_idle_coding_checkouts!(older_than:)
    cutoff = older_than.ago
    freed = 0
    reclaimed = 0

    ChatSession.where.not(coding_checkout_branch: nil)
               .where.not(workspace_path: nil)
               .where("COALESCE(last_message_at, updated_at) < ?", cutoff)
               .find_each do |chat_session|
      break if reclaimed >= MAINTENANCE_SWEEP_BATCH_LIMIT

      bytes = reclaim_coding_checkout!(chat_session)
      next unless bytes.positive?

      freed += bytes
      reclaimed += 1
      sleep(MAINTENANCE_SWEEP_PACE)
    rescue StandardError => e
      Rails.logger.warn("[ChatWorkspace] idle coding reclaim failed for chat #{chat_session.id}: #{e.class}: #{e.message}")
    end

    freed
  end

  # Enforces the instance-wide byte budget on retained Coding-Mode checkouts by
  # LRU-evicting the least-recently-active ones (each safely backed up first)
  # until total on-disk size is under budget. 0/negative budget = disabled.
  # Returns bytes freed.
  #
  # The sizing pass below (one low-priority `du -sk` treewalk per retained
  # checkout on this node) is paced with MAINTENANCE_SWEEP_PACE but, unlike
  # every other maintenance loop in this class, deliberately NOT capped by
  # MAINTENANCE_SWEEP_BATCH_LIMIT: correctly deciding whether the node is over
  # budget requires the up-to-date total across every retained checkout, and
  # sizing only the first N would let an under-counted `total` mask a real
  # over-budget node. The pacing still keeps each individual `du` from
  # bursting against live I/O; only the eviction loop after it — the tier that
  # actually costs real disk churn (git backup push + `rm -rf` of a
  # multi-gigabyte tree) — is capped per tick.
  def self.reclaim_coding_over_budget!(budget_bytes:)
    return 0 if budget_bytes.to_i <= 0

    scope = ChatSession.where.not(coding_checkout_branch: nil)
                       .where.not(workspace_path: nil)
                       .preload(repository_attachments: :attachable)
    scope = scope.preload(coworker_chat: :coworker) if ChatSession.reflect_on_association(:coworker_chat)
    entries = scope
                         .find_each.filter_map do |chat_session|
      repository = chat_session.repository
      next unless repository

      path = repo_path_for(chat_session, repository)
      next unless path.join(".git").directory?

      bytes = du_bytes(path)
      sleep(MAINTENANCE_SWEEP_PACE)

      {
        chat_session: chat_session,
        repository: repository,
        bytes: bytes,
        active_at: chat_session.last_message_at || chat_session.updated_at
      }
    end

    total = entries.sum { |e| e[:bytes] }
    return 0 if total <= budget_bytes

    freed = 0
    reclaimed = 0
    entries.sort_by { |e| e[:active_at] }.each do |entry|
      break if (total - freed) <= budget_bytes
      break if reclaimed >= MAINTENANCE_SWEEP_BATCH_LIMIT

      freed += new(entry[:chat_session]).reclaim_coding_checkout!(entry[:repository])
      reclaimed += 1
      sleep(MAINTENANCE_SWEEP_PACE)
    rescue StandardError => e
      Rails.logger.warn("[ChatWorkspace] budget coding reclaim failed for chat #{entry[:chat_session].id}: #{e.class}: #{e.message}")
    end

    freed
  end

  # Reclaims one chat's Coding-Mode checkout (backup + delete). Returns bytes freed.
  def self.reclaim_coding_checkout!(chat_session, repository = nil)
    repository ||= chat_session.repository
    return 0 unless repository

    new(chat_session).reclaim_coding_checkout!(repository)
  end

  # Explicitly reset the chat checkout for the next unrelated Coding Mode task.
  # Accepted submit_coding_changes no longer calls this automatically; it is the
  # destructive/fresh-main escape hatch operators can request when they want the
  # next handoff to start a new stack.
  def self.reset_after_coding_handoff!(chat_session, repository)
    new(chat_session).reset_after_coding_handoff!(repository)
  end

  def self.reset_coding_workspace!(chat_session, repository, confirm_discard: false)
    new(chat_session).reset_coding_workspace!(repository, confirm_discard: confirm_discard)
  end

  # On-disk size of a path in bytes. Uses `du -sk` (KB) for portability across
  # GNU (Linux worker) and BSD (macOS dev) — `du -sb` is GNU-only. Run at the
  # lowest I/O/CPU scheduling priority available (see Syrus::LowPriorityIo):
  # this treewalk exists purely for background budget bookkeeping and must
  # not compete with live chat turns or dependency installs for disk
  # bandwidth on the same worker.
  def self.du_bytes(path)
    return 0 unless File.exist?(path.to_s)

    capture = ProcessRunner.new(
      env: {}, command: Syrus::LowPriorityIo.wrap([ "du", "-sk", path.to_s ]),
      mounts: ProcessRunner.mounts(Pathname.new(path).dirname), network: "grader",
      timeout: 5.minutes, kind: "filesystem"
    ).capture
    return 0 unless capture.success?

    capture.stdout.to_i * 1024
  rescue StandardError
    0
  end

  # Removes a path via a low-I/O-priority `rm -rf` subprocess, falling back to
  # FileUtils.rm_rf if the subprocess can't run at all. Used only by
  # background maintenance (scheduled pruning/reclaim) — never on a path a
  # live chat turn is synchronously waiting on, where normal priority is
  # correct so the user isn't kept waiting for a deprioritized delete.
  def self.low_priority_rm_rf!(path)
    str = path.to_s
    make_path_writable!(str)
    capture = ProcessRunner.new(
      env: {}, command: Syrus::LowPriorityIo.wrap([ "rm", "-rf", "--", str ]),
      mounts: ProcessRunner.mounts(Pathname.new(str).dirname), network: "grader",
      timeout: 30.minutes, kind: "filesystem"
    ).capture
    return if capture.success?

    Rails.logger.warn("[ChatWorkspace] low_priority_rm_rf! falling back to FileUtils for #{str}: #{capture.stderr.strip}")
    rm_rf!(str)
  rescue StandardError => e
    Rails.logger.warn("[ChatWorkspace] low_priority_rm_rf! error for #{str}, falling back: #{e.class}: #{e.message}")
    rm_rf!(str)
  end

  # Walks chat-workspaces/ and agent_homes/chats/ and removes any
  # directory whose ChatSession no longer exists — heals leaks from
  # the era when chat deletion ran rm_rf on the web pod (where the
  # worker PVC isn't mounted) and never touched agent homes at all.
  def self.sweep_orphans!
    n = 0

    [ data_root.join("chat-workspaces"), data_root.join("agent_homes", "chats") ].each do |root|
      next unless root.exist?

      root.each_child do |child|
        break if n >= MAINTENANCE_SWEEP_BATCH_LIMIT

        next unless child.directory?

        id = Integer(child.basename.to_s, exception: false)
        next unless id&.positive?
        next if ChatSession.exists?(id: id)

        low_priority_rm_rf!(child)
        n += 1
        sleep(MAINTENANCE_SWEEP_PACE)
      rescue StandardError => e
        Rails.logger.warn("[ChatWorkspace] orphan sweep error on #{child}: #{e.class}: #{e.message}")
      end
    end

    n
  end

  def initialize(chat_session, git: nil)
    @chat_session = chat_session
    @git = git || GitRunner.new
    @env = { "GIT_TERMINAL_PROMPT" => "0" }
  end

  def ensure_root!
    PerformanceLogging.phase("chat_startup.workspace_ensure", chat_session_id: @chat_session.id, capture_host_pressure: true) do
      path = self.class.path_for(@chat_session)
      FileUtils.mkdir_p(path.to_s)
      persist_workspace_path!(path)
      write_relay_credentials!
      path
    end
  end

  def attach_repository!(repository)
    ensure_root!
    path = self.class.repo_path_for(@chat_session, repository)

    make_checkout_writable!(path) if coworker_product_repository?(repository)

    if path.join(".git").directory?
      fast_forward!(repository, path)
    else
      clone!(repository, path)
    end

    @chat_session.chat_attachments.find_or_create_by!(attachable: repository)
    write_relay_credentials!
    protect_checkout_read_only!(path) if coworker_product_repository?(repository)
    path
  ensure
    protect_checkout_read_only!(path) if path && path.exist? && coworker_product_repository?(repository)
  end

  def runtime_workspace_for!(repository, ownership_scope: nil)
    source = self.class.repo_path_for(@chat_session, repository)
    return nil unless source.directory?
    return source unless coworker_product_repository?(repository) || ownership_scope.is_a?(Job)

    dest = self.class.runtime_checkout_path_for(@chat_session, repository, ownership_scope: ownership_scope)
    head = @git.run("rev-parse", "HEAD", chdir: source.to_s).strip
    if dest.join(".git").directory?
      @git.run("fetch", "--no-tags", source.to_s, head, chdir: dest.to_s, env: @env)
    else
      FileUtils.mkdir_p(dest.dirname.to_s)
      # --no-hardlinks: hard-linked objects would share mode bits with the
      # protected checkout, so chmods on either side would leak across.
      @git.run("clone", "--no-hardlinks", "--no-checkout", source.to_s, dest.to_s, env: @env)
    end
    @git.run("checkout", "--force", "--detach", head, chdir: dest.to_s)
    GitInfoExclude.ensure_entry!(dest, EXCLUDE_ENTRY)
    dest
  end

  def runtime_workspace_path_for(repository, ownership_scope: nil)
    if coworker_product_repository?(repository) || ownership_scope.is_a?(Job)
      self.class.runtime_checkout_path_for(@chat_session, repository, ownership_scope: ownership_scope)
    else
      self.class.repo_path_for(@chat_session, repository)
    end
  end

  # Resolve the exact source a provider is about to run. Product checkouts are
  # refreshed from the repository default branch before their disposable
  # runtime clone is reset; writable Coding Mode checkouts intentionally keep
  # their current branch/HEAD so previewing in-progress work remains possible.
  def refresh_runtime_source!(repository, ownership_scope: nil)
    product_checkout = coworker_product_repository?(repository) || ownership_scope.is_a?(Job)
    attach_repository!(repository) if product_checkout
    path = runtime_workspace_for!(repository, ownership_scope: ownership_scope)
    unless path&.join(".git")&.directory?
      raise RuntimeSessionProviders::ConfigurationError, "runtime checkout is unavailable"
    end

    revision = @git.run("rev-parse", "HEAD", chdir: path.to_s, env: @env).strip
    branch = @git.run("branch", "--show-current", chdir: path.to_s, env: @env).strip.presence
    {
      workspace_path: path.to_s,
      source_revision: revision,
      source_fingerprint: runtime_source_fingerprint(path),
      source_target_ref: product_checkout ? repository.default_branch : (branch || "HEAD"),
      source_target_revision: revision
    }
  end

  # Digest of HEAD plus the working tree's dirty and untracked content, so an
  # uncommitted edit changes it even though `source_revision` does not. Nil
  # (callers fall back to the revision) when the tree cannot be fingerprinted,
  # e.g. it exceeds the source delivery limits.
  def runtime_source_fingerprint(path)
    RuntimeRelay::SourceTree.build(path).fingerprint
  rescue RuntimeRelay::Error => e
    Rails.logger.info("[ChatWorkspace] runtime source fingerprint unavailable: #{e.message}")
    nil
  end

  # Coworker product checkouts share an OS user with the native agent process,
  # so mode bits are the strongest boundary available before the agent sandbox
  # can supply a true read-only mount. They make ordinary shell writes and all
  # Git persistence fail; a hostile process that chmods its own files remains
  # a known sandbox-level gap.
  def protect_checkout_read_only!(path)
    each_checkout_entry(path) { |entry, stat| File.chmod(stat.mode & ~0o222, entry) }
  end

  def make_checkout_writable!(path)
    each_checkout_entry(path) { |entry, stat| File.chmod(stat.mode | 0o200, entry) } if path.exist?
  end

  def each_checkout_entry(path)
    Find.find(path.to_s) do |entry|
      stat = File.lstat(entry)
      next if stat.symlink?

      yield entry, stat
    end
  end

  def coworker_product_repository?(repository)
    if @chat_session.respond_to?(:coworker_workspace_repository_id)
      unless defined?(@coworker_workspace_repository_id)
        @coworker_workspace_repository_id = @chat_session.coworker_workspace_repository_id
      end
      workspace_repository_id = @coworker_workspace_repository_id
      return repository.id != workspace_repository_id if workspace_repository_id
    end
    return false if repository.id == @chat_session.repository_id
    return false unless @chat_session.respond_to?(:coworker)

    coworker = @chat_session.coworker
    coworker.respond_to?(:kind) && coworker.kind == "coworker"
  end

  private :protect_checkout_read_only!, :make_checkout_writable!, :each_checkout_entry, :coworker_product_repository?

  def ensure_branch_checkout!(repository, branch_name, preserve_local_commits: false)
    ensure_root!
    path = self.class.repo_path_for(@chat_session, repository)
    if preserve_local_commits && path.join(".git").directory? && self.class.rebase_in_progress?(path)
      @chat_session.chat_attachments.find_or_create_by!(attachable: repository)
      GitInfoExclude.ensure_entry!(path, EXCLUDE_ENTRY)
      return path
    end

    current_branch = self.class.git_value(path, "branch", "--show-current")

    if path.join(".git").directory? && current_branch == branch_name
      fast_forward_branch!(repository, path, branch_name, preserve_local_commits: preserve_local_commits)
    else
      self.class.rm_rf!(path)
      full_clone_at_branch!(repository, path, branch_name)
    end

    @chat_session.chat_attachments.find_or_create_by!(attachable: repository)
    path
  end

  # Sets up a writable full-clone coding checkout on the repository default
  # branch. The default branch is just the local working ref; accepted
  # submit_coding_changes captures HEAD to an immutable `syrus/chat-...-handoff`
  # branch instead of requiring a persistent `syrus-chat-<id>` branch. The
  # coding_checkout_branch column remains as the restore/source ref for reclaim.
  def ensure_coding_checkout!(repository)
    path = self.class.repo_path_for(@chat_session, repository)
    existing_branch = @chat_session.coding_checkout_branch

    if existing_branch.present?
      # Already initialized. If the checkout is on disk, this is the normal
      # no-op. If it's gone, it was reclaimed to free disk (see
      # reclaim_coding_checkout!) — transparently re-materialize it, restoring
      # any uncommitted work, before the agent runs this turn. The agent must
      # never be able to tell the workspace was deleted.
      if path.join(".git").directory?
        configure_coding_checkout_author!(repository, path)
        write_relay_credentials!
        return path
      end

      ensure_root!
      restore_coding_checkout!(repository, path, existing_branch)
      configure_coding_checkout_author!(repository, path)
      @chat_session.chat_attachments.find_or_create_by!(attachable: repository)
      write_relay_credentials!
      return path
    end

    ensure_root!
    branch = repository.default_branch

    # Remove any existing shallow checkout so the full clone gets a clean slate.
    self.class.rm_rf!(path) if path.join(".git").directory?

    full_clone!(repository, path)
    configure_coding_checkout_author!(repository, path)
    @chat_session.update_columns(coding_checkout_branch: branch)
    @chat_session.chat_attachments.find_or_create_by!(attachable: repository)
    enqueue_prepare!(repository)
    write_relay_credentials!
    path
  end

  def refresh_relay_credentials!(repository)
    return nil unless @chat_session.repository_id == repository.id

    path = self.class.repo_path_for(@chat_session, repository)
    return nil unless path.join(".git").directory?

    ensure_root!
    write_relay_credentials!
    path
  end

  # Frees a Coding-Mode checkout's disk (the ~1-2 GB clone + installed deps)
  # while losing nothing. Default-branch chat work is backed up to the per-chat
  # WIP tag so Syrus never pushes local chat commits to the repository default
  # branch. Existing Job or user-created non-default branches are pushed to
  # their matching remote branch, with dirty work additionally snapshotted in
  # the WIP tag. Only after backup succeeds is the on-disk checkout removed.
  # `coding_checkout_branch` stays set to the source/restore ref so a later turn
  # re-materializes the checkout via ensure_coding_checkout!. Returns bytes freed.
  def reclaim_coding_checkout!(repository)
    branch = @chat_session.coding_checkout_branch
    return 0 if branch.blank?

    path = self.class.repo_path_for(@chat_session, repository)
    return 0 unless path.join(".git").directory?

    bytes = self.class.du_bytes(path)
    branch = backup_coding_checkout!(repository, path, branch)
    @chat_session.update_columns(coding_checkout_branch: branch) if branch != @chat_session.coding_checkout_branch
    self.class.low_priority_rm_rf!(path)
    clear_relay_credentials!
    bytes
  end

  # Resets the on-disk coding checkout to a clean default-branch tip and
  # re-queues prep so the next Coding Mode turn starts from a fresh baseline.
  def reset_after_coding_handoff!(repository)
    ensure_root!
    path = self.class.repo_path_for(@chat_session, repository)
    default_branch = repository.default_branch

    if path.join(".git").directory?
      reset_existing_checkout_to_default!(repository, path, default_branch)
    else
      self.class.rm_rf!(path) if path.exist?
      full_clone!(repository, path)
    end
    configure_coding_checkout_author!(repository, path)

    @chat_session.update_columns(
      coding_checkout_branch: default_branch,
      coding_checkout_uncommitted: false
    )
    mark_coding_handoff_stack_fresh!(repository)
    @chat_session.chat_attachments.find_or_create_by!(attachable: repository)
    delete_wip_tag!(repository, path)
    enqueue_prepare!(repository)
    write_relay_credentials!
    path
  end

  def coding_reset_status(repository)
    path = self.class.repo_path_for(@chat_session, repository)
    default_branch = repository.default_branch
    exists = path.join(".git").directory?
    current_branch = exists ? self.class.git_value(path, "branch", "--show-current") : nil
    head_sha = exists ? self.class.git_value(path, "rev-parse", "--short=12", "HEAD") : nil
    base_ref = "refs/remotes/origin/#{default_branch}"
    base_sha = exists ? self.class.git_value(path, "rev-parse", "--short=12", base_ref) : nil
    ahead_count = exists ? git_count(path, "rev-list", "--count", "#{base_ref}..HEAD") : 0
    dirty = exists && self.class.uncommitted_changes?(path)
    destructive = dirty || ahead_count.to_i.positive?
    configured_branch = @chat_session.coding_checkout_branch
    branch = current_branch.presence || configured_branch
    linked_job = Job.where(linked_chat_id: @chat_session.id, state: "coding", repository: repository).first
    checkout_job = branch.present? ? Job.where(repository: repository, branch_name: branch).first : nil

    {
      path: path.to_s,
      exists: exists,
      configured_branch: configured_branch,
      current_branch: current_branch,
      head_sha: head_sha,
      default_branch: default_branch,
      default_branch_ref: base_ref,
      default_branch_sha: base_sha,
      dirty: dirty,
      committed_ahead_count: ahead_count.to_i,
      destructive_reset_required: destructive,
      linked_coding_job: coding_status_job_payload(linked_job),
      active_checkout_job: coding_status_job_payload(checkout_job),
      valid_next_handoff_lanes: valid_coding_handoff_lanes(linked_job, checkout_job),
      prepare_status: @chat_session.coding_checkout_prepare_status,
      prepare_started_at: @chat_session.coding_checkout_prepare_started_at,
      prepare_finished_at: @chat_session.coding_checkout_prepare_finished_at,
      prepare_failure: @chat_session.coding_checkout_prepare_failure
    }
  end

  def reset_coding_workspace!(repository, confirm_discard: false)
    before = coding_reset_status(repository)
    if before[:destructive_reset_required] && !ActiveModel::Type::Boolean.new.cast(confirm_discard)
      raise ResetRefused.new(
        "reset_workspace would discard local work; call it again with confirm_discard: true to reset.",
        status: before
      )
    end

    path = reset_after_coding_handoff!(repository)
    after = coding_reset_status(repository)

    {
      reset: true,
      path: path.to_s,
      before: before,
      after: after
    }
  end

  def mark_coding_handoff_stack_fresh!(repository)
    @chat_session.set_artifact!(
      "coding_handoff_stack",
      {
        "repository_id" => repository.id,
        "lineage" => "fresh_main",
        "default_branch" => repository.default_branch,
        "updated_at" => Time.current.iso8601
      }
    )
  end

  def coding_status_job_payload(job)
    return nil unless job

    {
      id: job.id,
      slug: job.slug,
      state: job.state,
      branch_name: job.branch_name,
      linked_chat_id: job.linked_chat_id
    }
  end

  def valid_coding_handoff_lanes(linked_job, checkout_job)
    return [ "complete_implement_step" ] if linked_job
    return [ "open_in_coding_mode" ] if checkout_job&.implemented? || checkout_job&.approved?

    [ "submit_coding_changes" ]
  end

  # Sets up a writable coding checkout on an existing Job branch.
  # Idempotent: if coding_checkout_branch already equals branch_name, no-op.
  # Removes any existing checkout, then clones the repo directly at the given
  # branch so the agent can iterate on the Job's existing implementation.
  def ensure_job_branch_checkout!(repository, branch_name)
    path = self.class.repo_path_for(@chat_session, repository)

    if @chat_session.coding_checkout_branch == branch_name
      configure_coding_checkout_author!(repository, path) if path.join(".git").directory?
      return
    end

    ensure_root!

    self.class.rm_rf!(path) if path.join(".git").directory?
    full_clone_at_branch!(repository, path, branch_name)
    configure_coding_checkout_author!(repository, path)
    @chat_session.update_columns(coding_checkout_branch: branch_name)
    @chat_session.chat_attachments.find_or_create_by!(attachable: repository)
    enqueue_prepare!(repository)
    path
  end

  # Resets the coding checkout: switches to the default branch, releases any
  # non-default recorded branch locally, asks the shared ownership gate to
  # retire a safe scratch branch remotely, and clears the coding checkout state
  # on the session.
  def cancel_coding_checkout!(repository)
    branch = @chat_session.coding_checkout_branch
    return unless branch.present?

    path = self.class.repo_path_for(@chat_session, repository)
    default_branch = repository.default_branch

    if path.join(".git").directory?
      @git.run("switch", "--", default_branch, chdir: path.to_s, env: @env) rescue nil

      unless branch == default_branch
        @git.run("branch", "-D", "--", branch, chdir: path.to_s, env: @env) rescue nil
        BranchCleanup::Reconciler.new(
          repository: repository,
          user: @chat_session.user,
          branch_name: branch
        ).call
      end

      # Drop any WIP backup tag left by a prior reclaim (best-effort).
      begin
        @git.run(
          "push", authenticated_url(repository), "--delete", "refs/tags/#{wip_tag}",
          chdir: path.to_s, env: @env
        )
      rescue StandardError
        # Tag may not exist; silently continue
      end
    end

    @chat_session.update_columns(
      coding_checkout_branch: nil,
      coding_checkout_uncommitted: false
    )
    clear_relay_credentials!
  end

  def file_tree(repository, ref: nil)
    path = self.class.repo_path_for(@chat_session, repository)
    return nil unless path.join(".git").directory?

    return file_tree_at_ref(path, ref) if ref.present?

    capture = checked_git_capture("file tree", "ls-files", "--cached", "--others", "--exclude-standard", "-z",
      chdir: path.to_s, env: @env, limit: self.class::MAX_GIT_FILE_LIST_BYTES)
    return nil unless capture.success?

    files = capture.stdout.split("\0").reject do |relative_path|
      relative_path.blank? || relative_path.split("/").any? { |part| self.class::EXCLUDED_DIR_NAMES.include?(part) }
    end

    {
      files: files.uniq.sort,
      checkout_branch: @chat_session.coding_checkout_branch
    }
  end

  def file_content(repository, relative_path, ref: nil)
    path = self.class.repo_path_for(@chat_session, repository)
    return nil unless path.join(".git").directory?

    safe = safe_checkout_path(path, relative_path)
    return nil unless safe
    normalized_relative_path = safe.relative_path_from(path).to_s
    policy = workspace_file_read_policy(normalized_relative_path)
    return file_content_at_ref(path, normalized_relative_path, ref, policy:) if ref.present?
    safe = safe_checkout_path(path, normalized_relative_path, resolve_symlinks: true)
    return nil unless safe
    return nil unless safe&.file?

    size = safe.size
    limit = policy&.max_bytes || self.class::MAX_FILE_BYTES
    if size > limit && !policy
      return { content: nil, binary: false, too_large: true, size: size }
    end

    raw = safe.binread([ limit + 1, size ].min)
    binary = raw.include?("\x00")
    preview_kind = ChatFilePreview.viewer_kind(raw, path: normalized_relative_path, binary: binary)
    return { content: nil, binary: true, too_large: false, preview_kind: preview_kind }.compact if binary

    result = {
      content: bounded_file_content(raw, policy, size),
      binary: false,
      too_large: false,
      preview_kind: preview_kind
    }
    result[:truncated] = true if policy.present? && size > limit
    result
  end

  def file_bytes(repository, relative_path, ref: nil)
    result = file_bytes_result(repository, relative_path, ref: ref)
    result.status == :ok ? result.bytes : nil
  end

  def file_bytes_result(repository, relative_path, ref: nil)
    path = self.class.repo_path_for(@chat_session, repository)
    return FileBytesResult.new(status: :not_found, bytes: nil) unless path.join(".git").directory?

    safe = safe_checkout_path(path, relative_path)
    return FileBytesResult.new(status: :not_found, bytes: nil) unless safe
    normalized_relative_path = safe.relative_path_from(path).to_s
    return FileBytesResult.new(status: :forbidden, bytes: nil) if workspace_file_read_policy(normalized_relative_path)
    return file_bytes_at_ref_result(path, normalized_relative_path, ref) if ref.present?

    safe = safe_checkout_path(path, normalized_relative_path, resolve_symlinks: true)
    return FileBytesResult.new(status: :not_found, bytes: nil) unless safe&.file?
    return FileBytesResult.new(status: :too_large, bytes: nil) if safe.size > self.class::MAX_FILE_BYTES

    FileBytesResult.new(status: :ok, bytes: safe.binread)
  end

  # The preview root is the entry file's own directory: assets reachable from
  # the page are exactly the files beneath it, never the rest of the checkout.
  # Symlinks, submodules, dot-directories/files, dependency trees, ignored
  # files (live checkouts), credential-named files and anything the chat's read
  # policy denies are left out rather than followed. Entry first, then assets
  # shallowest-first, until the file-count or byte caps are reached.
  def html_preview_bundle(repository, relative_path, ref: nil)
    path = self.class.repo_path_for(@chat_session, repository)
    return preview_bundle_failure(:not_found) unless path.join(".git").directory?

    safe = safe_checkout_path(path, relative_path)
    return preview_bundle_failure(:not_found) unless safe

    entry = safe.relative_path_from(path).to_s
    return preview_bundle_failure(:unsupported) unless self.class::PREVIEW_HTML_EXTENSIONS.include?(File.extname(entry).downcase)
    return preview_bundle_failure(:forbidden) if preview_path_denied?(entry)

    root = File.dirname(entry)
    root = "" if root == "."
    candidates, revision_base =
      if ref.present?
        return preview_bundle_failure(:not_found) unless valid_commit_ref?(ref)

        preview_candidates_at_ref(path, ref, root)
      else
        preview_candidates_live(path, root)
      end
    return preview_bundle_failure(:not_found) unless candidates

    entry_candidate = candidates.find { |candidate| candidate[:path] == entry }
    return preview_bundle_failure(:not_found) unless entry_candidate
    return preview_bundle_failure(:too_large) if entry_candidate[:size] > self.class::PREVIEW_MAX_FILE_BYTES

    # A root-level page has no directory of its own to jail it, so the root
    # would be the whole checkout. Fail closed: only files the page itself
    # references (single level) are bundled alongside it.
    candidates = referenced_root_candidates(path, entry_candidate, candidates, ref) if root.empty?

    ordered = [ entry_candidate ] + (candidates - [ entry_candidate ]).sort_by { |candidate| [ candidate[:path].count("/"), candidate[:path] ] }
    files = {}
    skipped = []
    total = 0
    truncated = false
    ordered.each do |candidate|
      relative = root.empty? ? candidate[:path] : candidate[:path].delete_prefix("#{root}/")
      if candidate[:size] > self.class::PREVIEW_MAX_FILE_BYTES
        skipped << { path: relative, reason: "too_large" }
        next
      end
      if files.size >= self.class::PREVIEW_MAX_FILES || total + candidate[:size] > self.class::PREVIEW_MAX_TOTAL_BYTES
        skipped << { path: relative, reason: "limit" }
        truncated = true
        next
      end

      bytes = preview_candidate_bytes(path, candidate, ref)
      unless bytes
        skipped << { path: relative, reason: "unreadable" }
        next
      end

      files[relative] = bytes
      total += bytes.bytesize
    end

    digest = Digest::SHA256.new
    files.sort.each { |name, bytes| digest << name << "\0" << Digest::SHA256.digest(bytes) }
    revision = ref.present? ? revision_base : "#{revision_base}+#{digest.hexdigest[0, 12]}"
    PreviewBundleResult.new(
      status: :ok,
      root: root,
      entry: root.empty? ? entry : entry.delete_prefix("#{root}/"),
      revision: revision,
      files: files,
      skipped: skipped.first(100),
      truncated: truncated
    )
  end

  def coding_diff(repository, mode: :cumulative, ref: nil)
    path = self.class.repo_path_for(@chat_session, repository)
    return "" unless path.join(".git").directory?

    if ref.present?
      return "" unless valid_commit_ref?(ref)

      capture = checked_git_capture("coding diff", "diff", "#{ref}^..#{ref}",
        chdir: path.to_s, env: @env, limit: self.class::MAX_GIT_DIFF_BYTES)
      return capture.success? ? capture.stdout : ""
    end

    default_branch = repository.default_branch

    tracked_diff =
      if mode.to_sym == :turn
        # Uncommitted changes vs last commit
        capture = checked_git_capture("coding diff", "diff", "HEAD",
          chdir: path.to_s, env: @env, limit: self.class::MAX_GIT_DIFF_BYTES)
        capture.success? ? capture.stdout : ""
      else
        # All changes from remote base to current working tree
        capture = checked_git_capture("coding diff", "diff", "origin/#{default_branch}",
          chdir: path.to_s, env: @env, limit: self.class::MAX_GIT_DIFF_BYTES)
        capture.success? ? capture.stdout : ""
      end

    tracked_diff + untracked_files_diff(path, max_bytes: self.class::MAX_GIT_DIFF_BYTES - tracked_diff.bytesize)
  rescue GitOutputTooLarge
    raise
  rescue StandardError
    ""
  end

  def coding_commits(repository)
    path = self.class.repo_path_for(@chat_session, repository)
    return nil unless path.join(".git").directory?

    capture = checked_git_capture("coding commit list", "log", "--format=%H %ai %s", "-n", "50",
      chdir: path.to_s, env: @env, limit: self.class::MAX_GIT_FILE_LIST_BYTES)
    return { commits: [] } unless capture.success?

    commits = capture.stdout.lines.filter_map do |raw_line|
      line = raw_line.chomp
      next unless line =~ /\A([0-9a-f]{40}) (\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [+-]\d{4}) (.*)\z/

      {
        sha: Regexp.last_match(1),
        date: Regexp.last_match(2),
        message: Regexp.last_match(3).to_s.safe_byteslice(0, self.class::MAX_COMMIT_MESSAGE_BYTES)
      }
    end

    { commits: commits }
  rescue StandardError
    { commits: [] }
  end

  private

  def clone!(repository, path)
    FileUtils.mkdir_p(path.dirname.to_s)
    clone_args = [ "--depth", CLONE_DEPTH.to_s, "--branch", repository.default_branch, "--no-tags" ]
    clone_via_transport!(repository: repository, user: repository.user, dest: path, clone_args: clone_args, env: @env) do |retry_env|
      @git.run("clone", *clone_args, authenticated_url(repository), path.to_s, env: @env.merge(retry_env.to_h))
    end
    @git.run("remote", "set-url", "origin", repository.remote_url, chdir: path.to_s)
    GitInfoExclude.ensure_entry!(path, EXCLUDE_ENTRY)
  end

  def full_clone!(repository, path)
    full_clone_at_branch!(repository, path, repository.default_branch)
  end

  def full_clone_at_branch!(repository, path, branch)
    FileUtils.mkdir_p(path.dirname.to_s)
    clone_args = [ "--branch", branch, "--no-tags" ]
    clone_via_transport!(repository: repository, user: repository.user, dest: path, clone_args: clone_args, env: @env) do |retry_env|
      @git.run("clone", *clone_args, authenticated_url(repository), path.to_s, env: @env.merge(retry_env.to_h))
    end
    @git.run("remote", "set-url", "origin", repository.remote_url, chdir: path.to_s)
    GitInfoExclude.ensure_entry!(path, EXCLUDE_ENTRY)
  end

  def wip_tag
    "#{self.class::CODING_WIP_TAG_PREFIX}#{@chat_session.id}"
  end

  # Pushes everything needed to reproduce the checkout to the remote.
  # Returns the source ref to store in coding_checkout_branch for restoration.
  # Raises if a push fails, so the caller keeps the on-disk checkout.
  def backup_coding_checkout!(repository, path, branch)
    url = authenticated_url(repository)
    repository.with_lock do
      current = self.class.git_value(path, "branch", "--show-current").presence || branch

      if current == repository.default_branch
        backup_default_branch_checkout!(repository, url, path, repository.default_branch)
        return current
      end

      with_chat_push_ownership!(repository, current) do
        # Preserve any unpushed real commits on the active non-default branch.
        @git.push_owned_branch(
          url, branch: current, default_branch: repository.default_branch,
          chdir: path.to_s, env: @env
        )
      end

      # Snapshot uncommitted work (git status --porcelain includes untracked;
      #    .gitignored files like node_modules are excluded, so deps aren't backed
      #    up — they're re-installed on restore).
      unless self.class.uncommitted_changes?(path)
        delete_remote_wip_tag!(url, path) if remote_wip_tag_exists?(repository)
        return current
      end

      push_wip_snapshot!(url, path)
      current
    end
  end

  def with_chat_push_ownership!(repository, current, &)
    @chat_session.with_lock do
      with_chat_branch_ownership!(repository, current, @chat_session.coding_checkout_branch, &)
    end
  end

  def with_chat_branch_ownership!(repository, current, recorded)
    unless current == recorded
      raise GitRunner::BranchOwnershipError,
            "refusing to push #{current}: this chat owns only #{recorded}"
    end

    branch_job = Job.find_by(repository_id: repository.id, branch_name: current)
    return yield unless branch_job

    branch_job.with_lock do
      unless branch_job.branch_name == current && branch_job.repository_id == repository.id &&
          branch_job.linked_chat_id == @chat_session.id && branch_job.coding?
        raise GitRunner::BranchOwnershipError,
              "refusing to push #{current}: this chat does not hold that Job's Coding Mode claim"
      end

      yield
    end
  end

  # For default-branch chat work, never push `HEAD:refs/heads/<default>`.
  # Committed chat changes and an optional final WIP commit are instead stored
  # under the per-chat backup tag and restored into the local checkout later.
  def backup_default_branch_checkout!(repository, url, path, default_branch)
    clean = !self.class.uncommitted_changes?(path)
    if clean && rev_parse_path(path, "HEAD") == rev_parse_path(path, "refs/remotes/origin/#{default_branch}")
      delete_remote_wip_tag!(url, path) if remote_wip_tag_exists?(repository)
      return
    end

    clean ? push_wip_tag!(url, path, rev_parse_path(path, "HEAD")) : push_wip_snapshot!(url, path)
  end

  # Create the synthetic commit only long enough to push it. In particular,
  # leave it off the checked-out branch when the push fails so a retry cannot
  # publish the backup commit as an ordinary branch commit.
  def push_wip_snapshot!(url, path)
    original_head = rev_parse_path(path, "HEAD")
    committed = false
    @git.run("add", "-A", chdir: path.to_s, env: @env)
    @git.run(
      "-c", "user.email=syrus@localhost", "-c", "user.name=Syrus",
      "commit", "-m", "syrus wip backup", "--no-verify",
      chdir: path.to_s, env: @env
    )
    committed = true
    push_wip_tag!(url, path, rev_parse_path(path, "HEAD"))
  ensure
    @git.run("reset", original_head, chdir: path.to_s, env: @env) if committed
  end

  def push_wip_tag!(url, path, sha)
    @git.run("push", url, "+#{sha}:refs/tags/#{wip_tag}", chdir: path.to_s, env: @env)
  end

  # Re-materializes a reclaimed coding checkout from the remote, transparently
  # restoring any uncommitted work backed up as a WIP tag. Afterwards the
  # working tree looks exactly as it did before reclaim.
  def restore_coding_checkout!(repository, path, branch)
    self.class.rm_rf!(path) if path.exist?
    full_clone_at_branch!(repository, path, branch)

    if remote_wip_tag_exists?(repository)
      restore_wip_tag!(repository, path, default_branch: branch == repository.default_branch)
    end

    GitInfoExclude.ensure_entry!(path, EXCLUDE_ENTRY)
    enqueue_prepare!(repository)
  end

  def restore_wip_tag!(repository, path, default_branch:)
    url = authenticated_url(repository)
    @git.run("fetch", url, "+refs/tags/#{wip_tag}:refs/tags/#{wip_tag}", chdir: path.to_s, env: @env)

    if default_branch
      restore_default_branch_wip_tag!(path)
    else
      # The WIP commit's parent is the branch tip we just cloned, so applying it
      # is a clean patch. `-n` leaves it staged; `reset` unstages so it reads as
      # ordinary uncommitted work (new files become untracked again).
      GitMergeDrivers.register!(git: @git, path: path)
      @git.run("cherry-pick", "-n", wip_tag, chdir: path.to_s, env: @env)
      @git.run("reset", chdir: path.to_s, env: @env)
      # `cherry-pick -n` leaves CHERRY_PICK_HEAD set; clear the sequencer state
      # so the agent's next `git commit` behaves normally (no reused WIP message).
      @git.run("cherry-pick", "--quit", chdir: path.to_s, env: @env) rescue nil
    end

    delete_remote_wip_tag!(url, path)
    @git.run("tag", "-d", wip_tag, chdir: path.to_s, env: @env) rescue nil
  end

  def delete_remote_wip_tag!(url, path)
    @git.run("push", url, "--delete", "refs/tags/#{wip_tag}", chdir: path.to_s, env: @env)
  end

  def restore_default_branch_wip_tag!(path)
    @git.run("reset", "--hard", wip_tag, chdir: path.to_s, env: @env)
    return unless git_subject(path, "HEAD") == "syrus wip backup"

    @git.run("reset", "HEAD~1", chdir: path.to_s, env: @env)
  end

  def reset_existing_checkout_to_default!(repository, path, default_branch)
    default_ref = "refs/remotes/origin/#{default_branch}"
    @git.run(
      "fetch",
      authenticated_url(repository),
      "+refs/heads/#{default_branch}:#{default_ref}",
      "--prune",
      chdir: path.to_s,
      env: @env
    )
    @git.run("reset", "--hard", chdir: path.to_s, env: @env)
    @git.run("clean", "-ffdx", chdir: path.to_s, env: @env)
    @git.run("checkout", "-B", default_branch, default_ref, chdir: path.to_s, env: @env)
    @git.run("reset", "--hard", default_ref, chdir: path.to_s, env: @env)
    @git.run("clean", "-ffdx", chdir: path.to_s, env: @env)
    GitInfoExclude.ensure_entry!(path, EXCLUDE_ENTRY)
  end

  def delete_wip_tag!(repository, path)
    begin
      @git.run(
        "push", authenticated_url(repository), "--delete", "refs/tags/#{wip_tag}",
        chdir: path.to_s, env: @env
      )
    rescue StandardError
      # Tag may not exist; the reset should remain idempotent.
    end
    @git.run("tag", "-d", wip_tag, chdir: path.to_s, env: @env) rescue nil
  end

  def rev_parse_path(path, ref)
    @git.run("rev-parse", ref, chdir: path.to_s, env: @env).strip
  end

  def git_subject(path, ref)
    @git.run("log", "-1", "--format=%s", ref, chdir: path.to_s, env: @env).strip
  rescue StandardError
    nil
  end

  def enqueue_prepare!(repository)
    now = Time.current
    @chat_session.update_columns(
      coding_checkout_prepare_status: "queued",
      coding_checkout_prepare_started_at: nil,
      coding_checkout_prepare_finished_at: nil,
      coding_checkout_prepare_failure: nil,
      updated_at: now
    )
    ChatWorkspacePrepareJob.perform_later(@chat_session.id, repository.id)
  end

  def remote_wip_tag_exists?(repository)
    out = @git.run(
      "ls-remote", "--tags", authenticated_url(repository), "refs/tags/#{wip_tag}",
      env: @env
    )
    out.strip.present?
  end

  def git_count(path, *args)
    Integer(self.class.git_value(path, *args) || 0)
  rescue ArgumentError
    0
  end

  # ChatTurnJob re-runs this for every attached repository before each turn
  # (refresh_attached_repository_checkouts!), so it sits directly on the
  # latency between the operator's message and the agent starting. It is the
  # most frequently executed git operation in the product and was the one
  # clone/fetch path still going straight to the host -- `clone!` above has
  # used the mirror since it was written, and a chat turn was observed
  # waiting 237s on this fetch while the median fetch on the same host was
  # 0.31s.
  #
  # No verify_sha, unlike WorkflowWorkspace's branch refresh: this is a
  # read-only view of the default branch for a planning chat, so the
  # mirror's ~30s sync window is an accepted staleness window rather than
  # something to fall back over. The agent is separately told it may `git
  # fetch` / `git pull --ff-only` itself when current state matters
  # (Prompts::ChatSystem). Verification is reserved for the cases where a
  # stale commit would be wrong rather than merely old -- a Job's own branch
  # and Syrus-pinned commits (see git_mirror.md).
  def fast_forward!(repository, path)
    fast_forward_branch!(repository, path, repository.default_branch)
  end

  def fast_forward_branch!(repository, path, branch, preserve_local_commits: false)
    refspec = "+refs/heads/#{branch}:refs/remotes/origin/#{branch}"

    fetch_via_transport!(
      repository: repository, user: repository.user,
      refspec: refspec, chdir: path.to_s, env: @env
    ) do
      @git.run("fetch", authenticated_url(repository), refspec, "--prune", chdir: path.to_s, env: @env)
    end

    @git.run("switch", "--", branch, chdir: path.to_s)
    if preserve_local_commits
      ahead = @git.run("rev-list", "--count", "origin/#{branch}..HEAD", chdir: path.to_s).strip.to_i
      return GitInfoExclude.ensure_entry!(path, EXCLUDE_ENTRY) if ahead.positive?
    end

    GitMergeDrivers.register!(git: @git, path: path)
    @git.run("merge", "--ff-only", "origin/#{branch}", chdir: path.to_s)
    GitInfoExclude.ensure_entry!(path, EXCLUDE_ENTRY)
  end

  def persist_workspace_path!(path)
    return if @chat_session.workspace_path == path.to_s

    @chat_session.update_columns(workspace_path: path.to_s, updated_at: Time.current)
  end

  def authenticated_url(repository)
    token = GithubClient.for(repository: repository, user: repository.user).access_token
    repository.authenticated_push_url(token)
  end

  # Configures repo-local (never global) git identity on the writable Coding
  # Mode checkout, so the agent's own `git add -A && git commit -m ...` never
  # fails for want of a configured identity. Called after every checkout
  # (re)materialization -- fresh clone, restore, reset, job-branch checkout --
  # and before returning an already-existing checkout, so older checkouts
  # from before this existed self-heal on their next use.
  def configure_coding_checkout_author!(repository, path)
    identity = BotIdentity.for_owner(@chat_session.user, repository: repository)
    @git.configure_author(identity, chdir: path.to_s)
  end

  def write_relay_credentials!
    stamp_workspace_storage_key!

    relay_address = ChatWorkspaceRelay.ensure_running! || ChatWorkspaceRelay.relay_address
    return if relay_address.blank?
    return if @chat_session.coding_relay_address == relay_address && @chat_session.coding_relay_token.present?

    token = SecureRandom.hex(32)
    @chat_session.update_columns(coding_relay_address: relay_address, coding_relay_token: token)
  end

  # Stamps which worker's data root holds this chat's local checkout, so a
  # later relay refresh can be routed back to the same worker instead of
  # landing on an arbitrary one (see ChatCodingRelayRefreshJob routing).
  def stamp_workspace_storage_key!
    key = WorkerStorageIdentity.key
    return if @chat_session.workspace_storage_key == key

    @chat_session.update_columns(workspace_storage_key: key)
  end

  def clear_relay_credentials!
    @chat_session.update_columns(coding_relay_address: nil, coding_relay_token: nil)
  end

  # Returns a Pathname for relative_path resolved within checkout_dir, or nil
  # if the path is blank, contains traversal sequences, or escapes the root.
  def safe_checkout_path(checkout_dir, relative_path, resolve_symlinks: false)
    Syrus::PathJail.resolve!(checkout_dir, relative_path, resolve_symlinks: resolve_symlinks)
  rescue Syrus::PathJail::PathEscape
    nil
  end

  def file_content_at_ref(checkout_dir, relative_path, ref, policy: nil)
    return nil unless valid_commit_ref?(ref)

    spec = "#{ref}:#{relative_path}"
    type_capture = checked_git_capture("file type", "cat-file", "-t", spec,
      chdir: checkout_dir.to_s, env: @env, limit: 1.kilobyte)
    return nil unless type_capture.success? && type_capture.stdout.strip == "blob"

    size_capture = checked_git_capture("file size", "cat-file", "-s", spec,
      chdir: checkout_dir.to_s, env: @env, limit: 1.kilobyte)
    return nil unless size_capture.success?

    size = size_capture.stdout.to_i
    limit = policy&.max_bytes || self.class::MAX_FILE_BYTES
    if size > limit && !policy
      return { content: nil, binary: false, too_large: true, size: size }
    end

    show_capture = checked_git_capture("file content", "show", spec, chdir: checkout_dir.to_s, env: @env,
      limit: limit + 1)
    return nil unless show_capture.success?
    raw = show_capture.stdout

    binary = raw.include?("\x00")
    preview_kind = ChatFilePreview.viewer_kind(raw, path: relative_path, binary: binary)
    return { content: nil, binary: true, too_large: false, preview_kind: preview_kind }.compact if binary

    result = {
      content: bounded_file_content(raw, policy, size),
      binary: false,
      too_large: false,
      preview_kind: preview_kind
    }
    result[:truncated] = true if policy.present? && size > limit
    result
  end

  def file_bytes_at_ref_result(checkout_dir, relative_path, ref)
    return FileBytesResult.new(status: :not_found, bytes: nil) unless valid_commit_ref?(ref)

    spec = "#{ref}:#{relative_path}"
    size_capture = checked_git_capture("file size", "cat-file", "-s", spec,
      chdir: checkout_dir.to_s, env: @env, limit: 1.kilobyte)
    return FileBytesResult.new(status: :not_found, bytes: nil) unless size_capture.success?
    return FileBytesResult.new(status: :too_large, bytes: nil) if size_capture.stdout.to_i > self.class::MAX_FILE_BYTES

    capture = checked_git_capture("file bytes", "show", spec, chdir: checkout_dir.to_s, env: @env,
      limit: self.class::MAX_FILE_BYTES + 1)
    return FileBytesResult.new(status: :not_found, bytes: nil) unless capture.success?

    FileBytesResult.new(status: :ok, bytes: capture.stdout.b)
  end

  def workspace_file_read_policy(relative_path)
    return unless @chat_session.respond_to?(:workspace_file_read_policy)

    @chat_session.workspace_file_read_policy(relative_path)
  end

  def bounded_file_content(raw, policy, original_size)
    return decode_text_content(raw) unless policy && original_size > policy.max_bytes

    suffix = "\n\n#{policy.truncation_marker}\n"
    prefix = decode_text_content(raw).safe_byteslice(0, policy.max_bytes - suffix.bytesize)
    prefix + suffix
  end

  def decode_text_content(raw)
    raw.dup.force_encoding(Encoding::UTF_8).encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
  end

  def file_tree_at_ref(checkout_dir, ref)
    return nil unless valid_commit_ref?(ref)

    capture = checked_git_capture("file tree", "ls-tree", "-r", "-z", "--name-only", ref,
      chdir: checkout_dir.to_s, env: @env, limit: self.class::MAX_GIT_FILE_LIST_BYTES)
    return nil unless capture.success?

    files = capture.stdout.split("\0").reject do |relative_path|
      relative_path.blank? || relative_path.split("/").any? { |part| self.class::EXCLUDED_DIR_NAMES.include?(part) }
    end

    {
      files: files.sort,
      checkout_branch: @chat_session.coding_checkout_branch
    }
  end

  def preview_bundle_failure(status)
    PreviewBundleResult.new(status: status, root: nil, entry: nil, revision: nil, files: {}, skipped: [], truncated: false)
  end

  PREVIEW_REFERENCE_PATTERN = /(?:src|href|poster|data|srcset|content)\s*=\s*["']?([^"'\s>]+)|url\(\s*["']?([^"')\s]+)/i

  def referenced_root_candidates(checkout_dir, entry_candidate, candidates, ref)
    bytes = preview_candidate_bytes(checkout_dir, entry_candidate, ref)
    return [ entry_candidate ] unless bytes

    html = bytes.dup.force_encoding(Encoding::UTF_8).scrub
    referenced = html.scan(self.class::PREVIEW_REFERENCE_PATTERN).flatten.compact.flat_map do |value|
      value.split(",").map { |part| part.strip.split(/\s+/).first }
    end.filter_map do |value|
      next if value.blank? || value.match?(%r{\A([a-z][a-z0-9+.-]*:|//|#|/)}i)

      value.sub(/[?#].*\z/, "").delete_prefix("./")
    end.to_set
    candidates.select { |candidate| candidate == entry_candidate || referenced.include?(candidate[:path]) }
  end

  def preview_path_denied?(relative_path)
    parts = relative_path.split("/")
    return true if parts.any? { |part| part.start_with?(".") || self.class::EXCLUDED_DIR_NAMES.include?(part) }
    return true if parts.last.match?(self.class::PREVIEW_SECRET_NAME)

    workspace_file_read_policy(relative_path).present?
  end

  def under_preview_root?(relative_path, root)
    root.empty? || relative_path.start_with?("#{root}/")
  end

  # [candidates, "<full sha>"] for a commit. Only regular blobs: symlinks
  # (mode 120000) and submodules (160000) are never part of a bundle.
  def preview_candidates_at_ref(checkout_dir, ref, root)
    commit = checked_git_capture("preview commit", "rev-parse", "--verify", "--quiet", "#{ref}^{commit}",
      chdir: checkout_dir.to_s, env: @env, limit: 1.kilobyte)
    return [ nil, nil ] unless commit.success?

    sha = commit.stdout.strip
    listing = checked_git_capture("preview tree", "ls-tree", "-r", "-l", "-z", "--full-tree", sha,
      chdir: checkout_dir.to_s, env: @env, limit: self.class::MAX_GIT_FILE_LIST_BYTES)
    return [ nil, nil ] unless listing.success?

    candidates = listing.stdout.split("\0").filter_map do |entry|
      meta, name = entry.split("\t", 2)
      mode, type, oid, size = meta.to_s.split(" ")
      next unless name && type == "blob" && %w[100644 100755].include?(mode)
      next unless under_preview_root?(name, root) && !preview_path_denied?(name)

      { path: name, size: size.to_i, oid: oid }
    end
    [ drop_ignored_at_ref(checkout_dir, sha, candidates), sha ]
  end

  # Applies the .gitignore files committed in the selected tree (never the
  # live checkout's) so a tracked-but-ignored path stays unavailable to a
  # preview. Fails closed: if ignore evaluation fails, nothing is served.
  def drop_ignored_at_ref(checkout_dir, sha, candidates)
    return candidates if candidates.empty?

    names = checked_git_capture("preview ignore files", "ls-tree", "-r", "-z", "--full-tree", sha,
      chdir: checkout_dir.to_s, env: @env, limit: self.class::MAX_GIT_FILE_LIST_BYTES)
    return [] unless names.success?

    # Only ignore files that can affect a candidate: those in a candidate's
    # directory or one of its ancestors. Unrelated ones are never read.
    relevant_dirs = candidates.each_with_object(Set.new([ "" ])) do |c, dirs|
      parts = File.dirname(c[:path]).split("/").reject { |part| part == "." }
      parts.each_index { |i| dirs << parts[0..i].join("/") }
    end
    # Only regular blobs count: Git never follows a symlinked .gitignore.
    ignore_files = names.stdout.split("\0").filter_map do |entry|
      meta, n = entry.split("\t", 2)
      mode, type = meta.to_s.split(" ")
      next unless n && type == "blob" && %w[100644 100755].include?(mode)

      n if File.basename(n) == ".gitignore" && relevant_dirs.include?(File.dirname(n).sub(/\A\.\z/, ""))
    end
    return candidates if ignore_files.empty?
    # Fail closed (serve nothing) beyond the aggregate bounds.
    return [] if ignore_files.size > self.class::PREVIEW_MAX_IGNORE_FILES

    total_bytes = 0

    Dir.mktmpdir("syrus-preview-ignore") do |tmp|
      tmp_dir = Pathname.new(tmp).realpath
      return [] unless @git.capture("init", "--quiet", chdir: tmp_dir.to_s, env: @env, limit: 1.kilobyte).success?

      ignore_files.each do |ignore_path|
        blob = checked_git_capture("preview ignore blob", "show", "#{sha}:#{ignore_path}",
          chdir: checkout_dir.to_s, env: @env, limit: 1.megabyte)
        return [] unless blob.success?

        total_bytes += blob.stdout.bytesize
        return [] if total_bytes > self.class::PREVIEW_MAX_IGNORE_BYTES

        dest = tmp_dir.join(ignore_path)
        FileUtils.mkdir_p(dest.dirname)
        File.binwrite(dest, blob.stdout.b)
      end

      stdin = candidates.map { |c| c[:path] }.join("\0") + "\0"
      check = checked_git_capture("preview check-ignore", "-c", "core.excludesFile=/dev/null",
        "check-ignore", "--no-index", "-z", "--stdin", chdir: tmp_dir.to_s, env: @env,
        stdin_data: stdin, limit: self.class::MAX_GIT_FILE_LIST_BYTES)
      # Exit 1 means "nothing ignored"; anything above that is a failure.
      return [] unless check.success? || check.result.exit_status == 1

      ignored = check.stdout.split("\0").to_set
      candidates.reject { |c| ignored.include?(c[:path]) }
    end
  end

  def preview_candidates_live(checkout_dir, root)
    head = checked_git_capture("preview head", "rev-parse", "--verify", "--quiet", "HEAD",
      chdir: checkout_dir.to_s, env: @env, limit: 1.kilobyte)
    listing = checked_git_capture("preview files", "ls-files", "--cached", "--others", "--exclude-standard", "-z",
      chdir: checkout_dir.to_s, env: @env, limit: self.class::MAX_GIT_FILE_LIST_BYTES)
    return [ nil, nil ] unless listing.success?

    candidates = listing.stdout.split("\0").uniq.filter_map do |name|
      next if name.blank? || !under_preview_root?(name, root) || preview_path_denied?(name)

      stat = begin
        File.lstat(checkout_dir.join(name))
      rescue SystemCallError
        nil
      end
      next unless stat&.file?

      { path: name, size: stat.size }
    end
    [ candidates, head.success? ? "live-#{head.stdout.strip[0, 12]}" : "live" ]
  end

  def preview_candidate_bytes(checkout_dir, candidate, ref)
    if ref.present?
      capture = checked_git_capture("preview blob", "cat-file", "blob", candidate[:oid],
        chdir: checkout_dir.to_s, env: @env, limit: self.class::PREVIEW_MAX_FILE_BYTES + 1)
      return capture.success? ? capture.stdout.b : nil
    end

    safe = safe_checkout_path(checkout_dir, candidate[:path], resolve_symlinks: true)
    return nil unless safe&.file?
    return nil unless safe.relative_path_from(checkout_dir.realpath).to_s == candidate[:path]

    safe.binread
  rescue SystemCallError
    nil
  end

  def valid_commit_ref?(ref)
    ref.to_s.match?(self.class::COMMIT_SHA_PATTERN)
  end

  # Plain `git diff` never reports untracked files, no matter which ref it's
  # compared against -- they aren't in the index or any tree yet. Synthesize
  # a "new file" diff section per untracked path via `--no-index` so newly
  # created files show up in the Coding Mode diff the same as modified ones.
  def untracked_files_diff(path, max_bytes: self.class::MAX_GIT_DIFF_BYTES)
    files_capture = checked_git_capture("untracked file list", "ls-files", "--others", "--exclude-standard", "-z",
      chdir: path.to_s, env: @env, limit: self.class::MAX_GIT_FILE_LIST_BYTES)
    return "" unless files_capture.success?

    output = +""
    files_capture.stdout.split("\x00").each do |relative|
      next if relative.blank?

      remaining = max_bytes - output.bytesize
      raise GitOutputTooLarge, "coding diff exceeded #{self.class::MAX_GIT_DIFF_BYTES} bytes" unless remaining.positive?

      diff_capture = checked_git_capture("untracked file diff", "diff", "--no-index", "--", "/dev/null", relative,
        chdir: path.to_s, env: @env, limit: remaining)
      chunk = diff_capture.stdout
      raise GitOutputTooLarge, "coding diff exceeded #{self.class::MAX_GIT_DIFF_BYTES} bytes" if chunk.bytesize > remaining

      output << chunk
    end
    output
  end

  def checked_git_capture(label, *args, **options)
    capture = @git.capture(*args, **options)
    if capture.stdout_truncated || capture.stderr_truncated
      raise GitOutputTooLarge, "#{label} exceeded the #{options.fetch(:limit)}-byte capture limit"
    end

    capture
  end
end
