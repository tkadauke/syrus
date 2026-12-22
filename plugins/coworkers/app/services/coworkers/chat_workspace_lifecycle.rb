require "fileutils"
require "tmpdir"

class Coworkers::ChatWorkspaceLifecycle
  include Syrus::Host::ChatWorkspaceLifecycle
  MAX_PUSH_ATTEMPTS = 3
  MAX_RESOLUTION_ATTEMPTS = 2
  MAX_SYNC_ATTEMPTS = 3
  RESOLUTION_TIMEOUT = 1.hour
  BACKGROUND_GIT_TIMEOUT = 1.minute

  class << self
    def applies_to?(chat_session:)
      Coworkers::Chat.exists?(chat_session_id: chat_session.id)
    end

    def prepare!(chat_session:)
      new(chat_session).prepare!
    end

    def finalize!(chat_session:)
      new(chat_session).finalize!
    end
  end

  def initialize(chat_session, git: Syrus::Host::GitRunner.new, remote_url: nil, repository: nil, resolver: nil)
    @chat = chat_session
    @resolver = resolver
    @link = Coworkers::Chat.includes(:coworker).find_by!(chat_session_id: chat_session.id)
    @coworker = @link.coworker
    @repository = repository || workspace_repository
    @git = git
    @remote_url = remote_url || @repository.authenticated_url(user: @coworker.owner_user)
    @env = { "GIT_TERMINAL_PROMPT" => "0" }
  end

  def prepare!
    ensure_chat_branch!
    Syrus::Host::ChatWorkspaces.ensure_root!(@chat)
    path = checkout_path
    unless path.join(".git").directory?
      FileUtils.rm_rf(path.to_s)
      FileUtils.mkdir_p(path.dirname.to_s)
      clone_branch!(chat_branch, path.to_s)
      @chat.chat_attachments.find_or_create_by!(attachable: @repository)
    else
      synchronize_from_home!(path)
    end
    @git.configure_author(identity, chdir: path.to_s)
    path
  end

  def finalize!(schedule_background: true)
    path = checkout_path
    return unless path.join(".git").directory?
    pending = active_conflict
    return resolve_pending_conflict!(path, pending) if pending

    conflicts = unmerged_files(path)
    if conflicts.any?
      terminal = terminal_conflict(files: conflicts, source_branch: chat_branch)
      if terminal && conflict_markers(path, conflicts).empty?
        terminal.update!(state: "pending")
        return resolve_pending_conflict!(path, terminal)
      end
      conflict = terminal ||
        record_conflict!(files: conflicts, versions: conflict_versions(path, conflicts),
          detail: "The conflict still needs manual resolution.", source_branch: chat_branch)
      conflict.update!(state: "failed")
      return post_conflict!(files: conflicts, detail: conflict.detail, conflict:)
    end

    marked = uncommitted_marker_files(path)
    return hold_marker_files!(path, marked) if marked.any?

    commit_turn!(path)
    Coworkers::UnsavedWorkspace.new(@chat).attempt(branch: chat_branch, path:, operation: "chat_branch", schedule_background:) do
      push_chat_branch!(path)
      outcome = merge_into_home!(chat_branch)
      resolve_failed_conflicts!(chat_branch) if outcome == :merged
      outcome
    end
  end

  # Background runs share the exact home-branch merge/retry/conflict path used
  # at chat turn end. Their run ref preserves the completed work until the
  # home merge succeeds, after which it is safely compare-and-deleted.
  def finalize_background!(path:, workflow:)
    path = Pathname(path)
    return :unavailable unless path.join(".git").directory?

    with_git_timeout(BACKGROUND_GIT_TIMEOUT) do
      source_branch = "coworkers/run/#{@coworker.id}-#{workflow.id}"
      @git.configure_author(identity, chdir: path.to_s)
      marked = uncommitted_marker_files(path)
      if git_run("status", "--porcelain", chdir: path.to_s).present?
        git_run("add", "--all", chdir: path.to_s)
        git_run("commit", "-m", "Update @#{@coworker.handle} from background run", chdir: path.to_s)
      end
      push_guard.allow!(source_branch)
      git_run("push", "--porcelain", @remote_url, "HEAD:refs/heads/#{source_branch}", chdir: path.to_s, env: @env)
      if marked.any?
        # Preserved on the immutable run ref only; marker text never reaches home.
        ref = git_run("rev-parse", "HEAD", chdir: path.to_s).strip
        return post_conflict!(files: marked, detail: "Conflict markers were left in the background run's files.",
          source_branch:, ref:)
      end
      source_sha = git_run("rev-parse", "HEAD", chdir: path.to_s).strip
      outcome = merge_into_home!(source_branch, conflict_checkout: path)
      delete_merged_run_ref(source_branch, source_sha) if outcome == :merged
      outcome
    end
  end

  def expire_conflict!(conflict)
    conflict.with_lock do
      return :resolved unless conflict.state == "pending"
      if conflict.expires_at.future?
        Coworkers::WorkspaceConflictTimeoutJob.set(wait_until: conflict.expires_at).perform_later(conflict.id)
        return :pending_resolution
      end

      conflict.update!(state: "failed", detail: "Automatic workspace conflict resolution timed out.")
      post_conflict!(files: Array(conflict.files), detail: conflict.detail,
        source_branch: conflict.source_branch, ref: conflict.recovery_ref, conflict:)
    end
  end

  private

  def home_branch = "coworkers/#{@coworker.handle}"
  def chat_branch = "coworkers/chat/#{@coworker.id}-#{@chat.id}"
  def identity = Coworkers::GitIdentity.new(name: @coworker.name, handle: @coworker.handle)
  def push_guard = (@push_guard ||= Coworkers::PushGuard.new(coworker: @coworker))
  def checkout_path = Syrus::Host::ChatWorkspaces.repo_path_for(@chat, @repository)

  def delete_merged_run_ref(branch, expected_sha)
    remote_workspace.guarded_delete_if_matches!(branch, expected_sha:, guard: push_guard)
  rescue Coworkers::RemoteWorkspace::RefChanged => error
    Rails.logger.warn("[Coworkers::ChatWorkspaceLifecycle] retained changed run ref: #{error.message}")
  rescue StandardError => error
    Rails.logger.warn("[Coworkers::ChatWorkspaceLifecycle] run ref cleanup deferred: #{Syrus::Host::GitRunner.redact(error.message)}")
  end

  def remote_workspace
    Coworkers::RemoteWorkspace.for_coworker(@coworker, git: @git, authenticated_url: @remote_url)
  end

  def workspace_repository
    @coworker.workspace_repository
  end

  # A background run persists through the home branch, while a chat keeps a
  # long-lived branch and checkout. Refresh only at the start of an owner turn:
  # changing this checkout from the background worker would race the live turn.
  def synchronize_from_home!(path)
    MAX_SYNC_ATTEMPTS.times do |attempt|
      git_run("fetch", @remote_url,
        "refs/heads/#{home_branch}:refs/remotes/origin/coworker-home", chdir: path.to_s, env: @env)
      home_sha = git_run("rev-parse", "refs/remotes/origin/coworker-home", chdir: path.to_s).strip
      local_sha = git_run("rev-parse", "HEAD", chdir: path.to_s).strip
      return :synchronized if home_sha == local_sha

      unsafe_reason = synchronization_blocker(path)
      return warn_stale_checkout!(path, unsafe_reason, persisted_home_sha: home_sha) if unsafe_reason

      merge = git_capture("merge", "--ff-only", home_sha, chdir: path.to_s, env: @env)
      unless merge.success?
        return warn_stale_checkout!(path, "the chat branch has changes that cannot be fast-forwarded",
          persisted_home_sha: home_sha)
      end

      current_home_sha = remote_branch_sha(home_branch)
      next if current_home_sha.present? && current_home_sha != home_sha && attempt < MAX_SYNC_ATTEMPTS - 1

      if current_home_sha != home_sha
        return warn_stale_checkout!(path, "the coworker home branch kept moving", persisted_home_sha: current_home_sha)
      end

      push_guard.allow!(chat_branch)
      git_run("push", "--porcelain", @remote_url, "HEAD:refs/heads/#{chat_branch}", chdir: path.to_s, env: @env)
      return :synchronized
    end
  rescue Syrus::Host::GitRunner::GitError => error
    warn_stale_checkout!(path, "Git synchronization failed: #{Syrus::Host::GitRunner.redact(error.message)}")
  end

  def synchronization_blocker(path)
    return "an unresolved workspace conflict is being recovered" if active_conflict
    return "a rebase is in progress" if rebase_in_progress?(path)
    return "the index contains unmerged files" if unmerged_files(path).any?
    "the checkout contains uncommitted work" if git_run("status", "--porcelain", chdir: path.to_s).present?
  end

  def rebase_in_progress?(path)
    %w[rebase-merge rebase-apply].any? do |name|
      git_path = git_run("rev-parse", "--git-path", name, chdir: path.to_s).strip
      File.exist?(Pathname(path).join(git_path))
    end
  end

  def remote_branch_sha(branch)
    @git.run("ls-remote", "--heads", @remote_url, "refs/heads/#{branch}", env: @env).split.first
  end

  def warn_stale_checkout!(path, reason, persisted_home_sha: nil)
    local_sha = git_run("rev-parse", "HEAD", chdir: path.to_s).strip rescue nil
    home_sha = persisted_home_sha || (remote_branch_sha(home_branch) rescue nil)
    warning = { "reason" => reason, "chat_sha" => local_sha, "home_sha" => home_sha }.compact
    previous = @chat.messages.where(role: "system").order(id: :desc).find do |message|
      message.content.to_h["coworker_workspace_sync_warning"] == warning
    end
    return :stale if previous

    text_key = home_sha.present? && home_sha != local_sha ? "workspace_sync_stale" : "workspace_sync_unavailable"
    @chat.messages.create!(role: "system", skip_turn_trigger: true, content: {
      "text" => I18n.t("api.coworkers.#{text_key}", reason:),
      "prominent" => true,
      "system_label" => I18n.t("api.coworkers.workspace_sync_warning_label"),
      "system_tone" => "warning",
      "coworker_workspace_sync_warning" => warning
    })
    :stale
  end

  def ensure_chat_branch!
    return if @git.run("ls-remote", "--heads", @remote_url, "refs/heads/#{chat_branch}", env: @env).present?

    Dir.mktmpdir("syrus-coworker-chat-") do |dir|
      clone_branch!(home_branch, dir)
      @git.run("switch", "-c", chat_branch, chdir: dir)
      push_guard.allow!(chat_branch)
      @git.run("push", "--porcelain", @remote_url, "HEAD:refs/heads/#{chat_branch}", chdir: dir, env: @env)
    end
  rescue Syrus::Host::GitRunner::GitError
    # Another worker may have created the immutable chat ref concurrently.
    raise unless @git.run("ls-remote", "--heads", @remote_url, "refs/heads/#{chat_branch}", env: @env).present?
  end

  def commit_turn!(path)
    return if @git.run("status", "--porcelain", chdir: path.to_s).blank?

    @git.configure_author(identity, chdir: path.to_s)
    @git.run("add", "--all", chdir: path.to_s)
    @git.run("commit", "-m", "Update @#{@coworker.handle} from chat #{@chat.id}", chdir: path.to_s)
  end

  def push_chat_branch!(path)
    push_guard.allow!(chat_branch)
    @git.run("push", "--porcelain", @remote_url, "HEAD:refs/heads/#{chat_branch}", chdir: path.to_s, env: @env)
  end

  def merge_into_home!(source_branch, conflict_checkout: checkout_path)
    MAX_PUSH_ATTEMPTS.times do |attempt|
      outcome = merge_once(source_branch, conflict_checkout:)
      return outcome unless outcome == :retry
      raise Syrus::Host::GitRunner::GitError.new([ "merge", home_branch ], 1, "home branch kept moving") if attempt == MAX_PUSH_ATTEMPTS - 1
    end
  end

  def merge_once(source_branch, conflict_checkout:)
    Dir.mktmpdir("syrus-coworker-merge-") do |dir|
      clone_branch!(home_branch, dir)
      @git.configure_author(identity, chdir: dir)
      git_run("fetch", @remote_url, "refs/heads/#{source_branch}:refs/remotes/origin/coworker-source", chdir: dir, env: @env)
      # Keep MERGE_HEAD and the uncommitted merged tree available until the
      # final tree has passed persistence validation. A successful merge
      # driver is not proof that it did not write conflict-marker text.
      # --no-ff is required here because --no-commit cannot stop a
      # fast-forward. Always producing an uncommitted merge keeps MERGE_HEAD
      # available so even an already-committed source tree is validated before
      # the persistent branch advances.
      source_subject = git_run("log", "-1", "--format=%s", "origin/coworker-source", chdir: dir).strip
      merge = git_capture("merge", "--no-ff", "--no-commit", "-m", source_subject,
        "origin/coworker-source", chdir: dir, env: @env)
      unless merge.success?
        resolution = resolve_semantic_conflict!(dir, merge, source_branch:, conflict_checkout:)
        return resolution unless resolution == :resolved
      end

      if merge.success? && merge_in_progress?(dir)
        resolution = validate_clean_merge!(dir, source_branch:)
        return resolution unless resolution == :resolved
      end

      git_run("push", "--porcelain", @remote_url, "HEAD:refs/heads/#{push_guard.allow!(home_branch)}", chdir: dir, env: @env)
      :merged
    rescue Syrus::Host::GitRunner::GitError => error
      raise unless Syrus::Host::GitPushResult.non_fast_forward?(error)
      :retry
    end
  end

  # Deterministic merging (including union-merge attributes) already failed.
  # Prefer a validated agent resolution; the persistent branch only advances
  # when the caller pushes a resolved merge. Without an available agent the
  # pre-existing hand-off to the coworker's next turn applies.
  def resolve_semantic_conflict!(dir, merge, source_branch:, conflict_checkout:)
    resolver = conflict_resolver
    return report_conflict!(dir, merge, source_branch:, conflict_checkout:) unless resolver&.available?

    outcome = resolver.call(dir:)
    return :resolved if outcome.resolved?

    preserve_and_notify_failed_resolution!(dir, outcome, source_branch:)
  end

  def validate_clean_merge!(dir, source_branch:)
    resolver = conflict_resolver
    failure = resolver.validate_merge(dir:)
    unless failure
      resolver.commit_validated_merge!(dir:)
      return :resolved
    end

    outcome = resolver.call(dir:, files: failure.files)
    return :resolved if outcome.resolved?

    preserve_and_notify_failed_resolution!(dir, outcome, source_branch:)
  end

  def merge_in_progress?(dir)
    git_capture("rev-parse", "--verify", "MERGE_HEAD", chdir: dir).success?
  end

  def conflict_resolver
    @resolver ||= Coworkers::ConflictResolver.new(coworker: @coworker, user: @coworker.owner_user,
      git: @git, env: @env, timeout: @git_timeout)
  end

  # The previous clean home HEAD stays untouched. Both clean parents are kept
  # on recovery refs and the owner is told once. The invalid attempted tree is
  # deliberately not committed: recovery must never make marker text durable.
  def preserve_and_notify_failed_resolution!(dir, outcome, source_branch:)
    token = "#{@coworker.id}-#{Time.current.strftime('%Y%m%d%H%M%S')}-#{SecureRandom.hex(3)}"
    { "home" => outcome.home_sha, "source" => outcome.source_sha }.each do |name, sha|
      ref = push_guard.allow_recovery!("coworker-recovery/#{token}/#{name}")
      git_run("push", "--porcelain", @remote_url, "#{sha}:refs/heads/#{ref}", chdir: dir, env: @env)
    end

    detail = "#{outcome.detail} Recovery refs coworker-recovery/#{token}/{home,source} " \
      "(home #{outcome.home_sha[0, 12]}, source #{outcome.source_sha[0, 12]}) " \
      "after #{outcome.attempts} agent attempts."
    conflict = terminal_conflict(files: outcome.files, source_branch:) ||
      record_conflict!(files: outcome.files,
        versions: outcome.files.index_with { "[See recovery ref #{outcome.source_sha}]" }, detail:, source_branch:,
        ref: outcome.source_sha)
    conflict.update!(state: "failed", detail:, recovery_ref: outcome.source_sha)
    post_conflict!(files: outcome.files, detail:, source_branch:, ref: outcome.source_sha, conflict:)
    :conflict
  end

  def report_conflict!(merge_path, merge, source_branch:, conflict_checkout:)
    files = unmerged_files(merge_path)
    leave_conflict_in_checkout!(conflict_checkout)
    conflict_ref = snapshot_background_conflict!(conflict_checkout, source_branch) if background_run_branch?(source_branch)
    record_conflict!(files:, versions: conflict_versions(conflict_checkout, files),
      detail: merge.stderr.to_s.last(500), source_branch:, ref: conflict_ref)
    :pending_resolution
  end

  def record_conflict!(files:, versions:, detail:, source_branch:, ref: nil)
    conflict = active_conflict || Coworkers::WorkspaceConflict.new(chat_session: @chat, repository: @repository)
    fresh = conflict.new_record?
    conflict.update!(source_branch:, recovery_ref: ref || conflict.recovery_ref, files:, versions:, detail:,
      attempt_count: conflict.persisted? ? conflict.attempt_count : 0, state: "pending",
      notified_at: fresh ? nil : conflict.notified_at, resolved_at: nil,
      expires_at: fresh ? RESOLUTION_TIMEOUT.from_now : conflict.expires_at)
    Coworkers::WorkspaceConflictTimeoutJob.set(wait_until: conflict.expires_at).perform_later(conflict.id)
    conflict
  end

  def resolve_pending_conflict!(path, conflict)
    files = Array(conflict.files)
    return :pending_resolution unless resolution_changed?(path, conflict)

    conflict.increment!(:attempt_count)
    markers = conflict_markers(path, files)
    return retry_or_fail!(conflict, files:, detail: "Conflict markers remain in #{markers.join(', ')}.") if markers.any?

    git_run("add", "--all", chdir: path.to_s)
    remaining = unmerged_files(path)
    return retry_or_fail!(conflict, files:, detail: "Unmerged index entries remain in #{remaining.join(', ')}.") if remaining.any?
    validation = git_capture("diff", "--check", "HEAD", chdir: path.to_s)
    return retry_or_fail!(conflict, files:,
      detail: "#{validation.stdout}#{validation.stderr}".last(500)) unless validation.success?

    stray = uncommitted_marker_files(path)
    return retry_or_fail!(conflict, files:, detail: "Conflict markers remain in #{stray.join(', ')}.") if stray.any?

    commit_turn!(path)
    push_chat_branch!(path)
    outcome = merge_into_home!(chat_branch)
    conflict.update!(state: "resolved", resolved_at: Time.current) if outcome == :merged
    outcome
  rescue Syrus::Host::GitRunner::GitError => error
    retry_or_fail!(conflict, files:, detail: error.output.to_s.last(500))
  end

  def retry_or_fail!(conflict, files:, detail:)
    if conflict.attempt_count < MAX_RESOLUTION_ATTEMPTS
      conflict.update!(detail:)
      return :pending_resolution
    end

    conflict.update!(state: "failed", detail:)
    post_conflict!(files:, detail:, source_branch: conflict.source_branch, ref: conflict.recovery_ref, conflict:)
  end

  def post_conflict!(files:, detail:, source_branch: chat_branch, ref: nil, conflict: nil)
    return :conflict if conflict&.notified_at?
    links = files.map do |file|
      query = { path: file, repository_id: @repository.id, ref: ref }.compact
      "/api/v1/app/chats/#{@chat.id}/source_file/raw?#{query.to_query}"
    end
    linked_files = files.zip(links).map { |file, link| "- [#{markdown_link_label(file)}](#{link})" }.join("\n")
    @chat.messages.create!(
      role: "system",
      content: {
        "text" => I18n.t("api.coworkers.workspace_conflict", branch: source_branch, files: linked_files),
        "body_format" => "markdown",
        "prominent" => true,
        "system_label" => I18n.t("api.coworkers.workspace_conflict_label"),
        "system_tone" => "warning",
        "coworker_workspace_conflict" => { "branch" => source_branch, "ref" => ref, "files" => files, "links" => links,
                                             "detail" => detail }
      }
    )
    conflict&.update!(notified_at: Time.current)
    :conflict
  end

  def active_conflict
    Coworkers::WorkspaceConflict.active.find_by(chat_session: @chat, repository: @repository)
  end

  def terminal_conflict(files:, source_branch:)
    Coworkers::WorkspaceConflict.where(chat_session: @chat, repository: @repository, state: "failed", source_branch:)
      .order(id: :desc).detect { |conflict| Array(conflict.files).sort == Array(files).sort }
  end

  def resolve_failed_conflicts!(source_branch)
    Coworkers::WorkspaceConflict.where(chat_session: @chat, repository: @repository,
      state: "failed", source_branch:).update_all(state: "resolved", resolved_at: Time.current, updated_at: Time.current)
  end

  def resolution_changed?(path, conflict)
    conflict.versions.to_h.any? do |relative, original|
      current = safe_conflict_content(path, relative)
      current && current != original
    end
  end

  def conflict_markers(path, files)
    files.select do |relative|
      content = safe_conflict_content(path, relative)
      content.nil? || (!content.include?("\0") && content.match?(/^(?:<<<<<<<|=======|>>>>>>>)(?: |$)/))
    rescue ArgumentError, Encoding::CompatibilityError
      true
    end
  end

  def conflict_versions(path, files)
    files.to_h do |relative|
      [ relative, safe_conflict_content(path, relative) || "[Conflict source unavailable: unsafe or missing file]" ]
    end
  end

  def safe_conflict_content(root, relative)
    candidate = Syrus::Host::PathJail.resolve!(root, relative)
    return if candidate.symlink? || !candidate.file?

    file = Syrus::Host::PathJail.resolve!(root, relative, resolve_symlinks: true)
    File.binread(file, Coworkers::PromptSection::MAX_FILE_BYTES).force_encoding(Encoding::UTF_8).scrub
  rescue Syrus::Host::PathJail::PathEscape, Errno::ENOENT, Errno::EACCES, Errno::ELOOP
    nil
  end

  # Changed or new text files that still carry git conflict-marker lines. A
  # turn must never commit these, whether or not the index looks clean.
  def uncommitted_marker_files(path)
    changed = git_run("diff", "--name-only", "HEAD", chdir: path.to_s).lines +
      git_run("ls-files", "--others", "--exclude-standard", chdir: path.to_s).lines
    Coworkers::ConflictResolver.files_with_markers(path, changed.map(&:strip).reject(&:blank?).uniq)
  end

  def hold_marker_files!(path, files)
    record_conflict!(files:, versions: conflict_versions(path, files),
      detail: "Conflict markers must be resolved before saving.", source_branch: chat_branch)
    :pending_resolution
  end

  def unmerged_files(path)
    git_run("diff", "--name-only", "--diff-filter=U", chdir: path.to_s).lines.map(&:strip).reject(&:blank?)
  end

  def markdown_link_label(value)
    value.gsub(/[\\\[\]]/) { |character| "\\#{character}" }
  end

  def leave_conflict_in_checkout!(path)
    git_run("fetch", @remote_url, "refs/heads/#{home_branch}:refs/remotes/origin/coworker-home", chdir: path.to_s, env: @env)
    git_capture("merge", "--no-edit", "origin/coworker-home", chdir: path.to_s, env: @env)
  end

  def background_run_branch?(branch)
    branch.start_with?("coworkers/run/")
  end

  def snapshot_background_conflict!(path, source_branch)
    # HEAD is the already-pushed immutable source parent. Keep the conflicted
    # index and working tree locally, but never turn their markers into a
    # durable merge commit.
    git_run("rev-parse", "HEAD", chdir: path.to_s).strip
  end

  def clone_branch!(branch, destination)
    git_run("clone", "--branch", branch, "--no-tags", @remote_url, destination, env: @env)
    # Never leave the authenticated transport URL in a checkout exposed to the
    # coworker's shell. Lifecycle operations pass it explicitly when needed.
    git_run("remote", "set-url", "origin", @repository.remote_url, chdir: destination)
  end

  def git_run(*args, **options)
    options[:timeout] = @git_timeout if @git_timeout
    @git.run(*args, **options)
  end

  def git_capture(*args, **options)
    options[:timeout] = @git_timeout if @git_timeout
    @git.capture(*args, **options)
  end

  def with_git_timeout(timeout)
    previous_timeout = @git_timeout
    @git_timeout = timeout
    yield
  ensure
    @git_timeout = previous_timeout
  end
end
