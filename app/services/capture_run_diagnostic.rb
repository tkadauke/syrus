require "fileutils"

# Snapshots the world at the moment a Run failed: the exception, a
# pile of git state from the worktree, a filtered environment, and
# repo/job metadata. Persists it as a RunDiagnostic so the operator
# (admin) can see what happened even after the worktree's gone.
#
# Best-effort. Any error inside the capture is logged and swallowed —
# the Run was already failing; we don't want to double-fault inside
# RunJob's rescue block.
class CaptureRunDiagnostic
  # Allowlisted env var names. Anything not in this list is dropped
  # from the snapshot — we don't want to accidentally persist
  # SYRUS_DATABASE_PASSWORD, RAILS_MASTER_KEY, the user's
  # claude_oauth_token, or anything else with secret bits.
  #
  # Names with `KUBERNETES_` prefix are matched by prefix below
  # (handles SERVICE_HOST, PORT_443_TCP_*, etc.).
  ENV_ALLOWLIST = %w[
    HOME
    USER
    PWD
    HOSTNAME
    LANG
    LC_ALL
    TZ
    PATH
    RAILS_ENV
    RAILS_LOG_LEVEL
    RAILS_MAX_THREADS
    RAILS_LOG_TO_STDOUT
    SYRUS_DATA_ROOT
    DB_HOST
    POD_NAME
    POD_NAMESPACE
    NODE_NAME
    GIT_SHA
  ].freeze

  ENV_ALLOWLIST_PREFIXES = %w[KUBERNETES_].freeze

  # Tail caps for transcript-style outputs that could otherwise blow
  # up DB row size on a chatty repo (large `git log` history,
  # 5000-line `git status` after a `git rm -r .` mistake, etc.).
  GIT_OUTPUT_TAIL = 8_000

  def self.capture(run, exception, workspace: nil)
    new(run, exception, workspace: workspace).call
  end

  def initialize(run, exception, workspace: nil)
    @run = run
    @exception = exception
    @workspace = workspace
  end

  def call
    return unless @run && @exception

    # Idempotency guard. RunJob can rescue the same failing Run from
    # competing workers/threads during shutdown; create_or_find_by keeps the
    # first snapshot without a check-then-insert race on run_id. Pass the id,
    # not the record: assigning the loser candidate into Run's has_one
    # inverse leaves it to be autosaved (and re-inserted) by the later run.save!.
    RunDiagnostic.create_or_find_by!(run_id: @run.id) do |diagnostic|
      diagnostic.error_class = @exception.class.name
      diagnostic.error_message = truncate(@exception.message, 4_000)
      diagnostic.error_backtrace = format_backtrace
      diagnostic.git_snapshot = capture_git_snapshot
      diagnostic.environment_snapshot = capture_environment_snapshot
      diagnostic.repo_snapshot = capture_repo_snapshot
      assign_problem(diagnostic)
    end
  rescue ActiveRecord::RecordNotUnique
    RunDiagnostic.find_by(run: @run)
  rescue StandardError => e
    Rails.logger.warn("[CaptureRunDiagnostic] failed for Run ##{@run&.id}: #{e.class}: #{e.message}")
    nil
  end

  private

  # A step that knew what went wrong says so on the exception (see
  # Steps::Base::StepFailed#problem). Recording it here is what lets the
  # classifier and the landing handlers read the step's own answer instead of
  # regex-matching their way back to it from the message.
  #
  # An exception that is not a StepFailed -- a GitRunner::GitError or an
  # Octokit error that escaped the step -- still carries structure (exit
  # status and git's own output; HTTP status), which FailureProblems reads
  # here so those failures never reach the classifier's text matching either.
  def assign_problem(diagnostic)
    problem = if @exception.respond_to?(:problem)
      @exception.problem
    else
      FailureProblems.for_exception(@exception)
    end
    diagnostic.problem_code = problem.code if problem
    diagnostic.problem_provenance = problem.provenance if problem
    diagnostic.problem_evidence = problem_evidence_with_vendor_error(problem)
  rescue StandardError => e
    # Never let describing a failure become a second failure.
    Rails.logger.warn("[CaptureRunDiagnostic] problem capture failed for Run ##{@run&.id}: #{e.class}: #{e.message}")
  end

  # The vendor error number is what later tells a lost database connection
  # from other failures; the message alone is not read for that.
  def problem_evidence_with_vendor_error(problem)
    evidence = (problem&.evidence || {}).to_h
    number = DatabaseConnectionLoss.error_number_for(@exception)
    evidence = evidence.merge(DatabaseConnectionLoss::ERROR_NUMBER_EVIDENCE_KEY => number) if number
    evidence.presence
  end

  def format_backtrace
    return nil unless @exception.backtrace
    @exception.backtrace.first(50).join("\n")
  end

  def capture_git_snapshot
    path = @workspace&.path
    return { "note" => "no workspace (Run failed before setup completed)" } unless path && File.directory?(path)

    {
      "head"            => safe_git("rev-parse", "HEAD",                          chdir: path),
      "symbolic_head"   => safe_git("symbolic-ref", "--short", "HEAD",            chdir: path),
      "branch_show"     => safe_git("branch", "--show-current",                   chdir: path),
      "status"          => safe_git("status", "--porcelain=v1", "-uall",          chdir: path),
      "log_recent"      => safe_git("log", "--oneline", "-20",                    chdir: path),
      "branches_local"  => safe_git("branch", "--list",                           chdir: path),
      "branches_remote" => safe_git("branch", "--remotes",                        chdir: path),
      "merge_base_main" => safe_git("merge-base",
                                    "origin/#{@run.job.repository.default_branch}",
                                    "HEAD",                                       chdir: path),
      "remote_v"        => safe_git("remote", "-v",                               chdir: path)
    }
  end

  # Run a git command, never raising; on failure (incl. the worktree
  # being gone or in a corrupt state), capture the error string in
  # the snapshot value. The whole point of this service is to
  # snapshot a failing run, so capturing what FAILS in git too is
  # essential information.
  def safe_git(*args, chdir:)
    output = GitRunner.new.run(*args, chdir: chdir.to_s)
    output.last(GIT_OUTPUT_TAIL)
  rescue StandardError => e
    "(#{e.class}: #{truncate(e.message, 600)})"
  end

  def capture_environment_snapshot
    ENV.each_with_object({}) do |(k, v), acc|
      next unless ENV_ALLOWLIST.include?(k) || ENV_ALLOWLIST_PREFIXES.any? { |p| k.start_with?(p) }
      acc[k] = v.to_s
    end.merge(
      "ruby_version"  => RUBY_VERSION,
      "rails_version" => Rails.version,
      "git_version"   => safe_command(%w[git --version])
    )
  end

  def safe_command(argv)
    capture = ProcessRunner.new(
      env: {}, command: argv, mounts: ProcessRunner.mounts(Dir.pwd),
      network: "grader", timeout: 30, kind: "diagnostic", run: @run
    ).capture
    capture.success? ? capture.stdout.strip : "(exit #{capture.result.exit_status})"
  rescue StandardError => e
    "(#{e.class}: #{e.message})"
  end

  def capture_repo_snapshot
    job = @run.job
    {
      "job_id"           => job&.id,
      "job_kind"         => job&.kind,
      "job_state"        => job&.state,
      "job_branch"       => job&.branch_name,
      "job_pr_number"    => job&.pr_number,
      "job_issue_number" => job&.issue_number,
      "origin" => job&.origin,
      "origin_id" => job&.origin_id,
      "repository_slug"  => job&.repository&.slug,
      "default_branch"   => job&.repository&.default_branch,
      "run_trigger_kind" => @run.trigger_kind,
      "run_state"        => @run.state,
      "run_started_at"   => @run.started_at&.iso8601,
      "run_turns"        => @run.agent_turns,
      "run_outcome"      => @run.agent_outcome,
      "command_spans"    => command_spans_snapshot,
      "workspace_path"   => @workspace&.path&.to_s
    }
  end

  def command_spans_snapshot
    @run.command_spans.ordered.limit(50).map do |span|
      {
        "id" => span.id,
        "sequence" => span.sequence,
        "name" => span.name,
        "command_excerpt" => truncate(CommandRedactor.redact(span.command_excerpt), 300),
        "started_at" => span.started_at&.iso8601,
        "finished_at" => span.finished_at&.iso8601,
        "duration_ms" => span.duration_ms,
        "exit_status" => span.exit_status,
        "outcome" => span.outcome,
        "hostname" => span.hostname,
        "metadata" => CommandRedactor.redact_value(span.metadata)
      }
    end
  end

  def truncate(string, limit)
    s = string.to_s
    return s if s.length <= limit
    "#{s[0, limit]}... [truncated #{s.length - limit} chars]"
  end
end
