class GithubClient
  USER_AGENT = "Syrus/0.1 (+https://github.com/tkadauke/syrus)".freeze
  DELETE_BRANCH_TRANSIENT_RETRY_DELAYS = [ 0.5, 1.5 ].freeze

  # Faraday connection timeouts. Octokit (and Faraday underneath) has
  # NO default timeouts — a slow or stalled socket against GitHub will
  # block the worker thread forever. That happened in prod: 4
  # PollMergeStateJob threads wedged for 4+ hours on hanging
  # pull_request reads. With shared queues, that can lock recurring
  # schedulers, app-event broadcasts, and PR-feedback polling behind them.
  #   open_timeout: TCP connect must complete in N seconds.
  #   timeout:      total request (incl. response read) capped at N.
  # Bound generously: GitHub's slowest documented endpoints (large
  # commit comparisons, etc.) finish well inside a minute when healthy.
  #
  # Octokit mutates the connection_options hash internally, so return
  # a fresh dup per call instead of freezing a constant.
  def self.connection_options
    { request: { open_timeout: 10, timeout: 30 } }
  end

  attr_reader :access_token, :auth_source

  def self.active_installation_for(repository:, user: nil)
    raise ArgumentError, "repository is required" unless repository

    membership_installation = user && repository.repository_memberships.find_by(user_id: user.id)&.installation
    installation = membership_installation || repository.installation
    installation if installation&.active?
  end

  def self.for(repository:, user: nil)
    raise ArgumentError, "repository is required" unless repository

    installation = active_installation_for(repository: repository, user: user)
    actor = user || repository.user

    if installation
      begin
        return new(repository: repository, user: actor, installation: installation, access_token: installation.fresh_token, auth_source: :installation)
      rescue Octokit::Unauthorized, Octokit::NotFound => e
        GithubAuthFallbackRecorder.record!(
          repository: repository,
          installation: installation,
          operation_type: "api_token_mint",
          error: e,
          refresh_attempted: true,
          refresh_succeeded: false
        )
        raise if actor.blank? || actor.github_token.blank?
      end
    end

    client = for_user(actor, repository: repository)
    client.note_installation_fallback!(installation) if installation
    client
  end

  # Resolves the GitHub identity that should author API-side actions (PR
  # creation) for a Job from the identity captured at Job creation. That
  # capture mirrors BotIdentity's precedence for git commit authorship; using
  # the stored mode here keeps later account or installation changes from
  # silently changing the PR author.
  def self.for_authorship(repository:, job:)
    return self.for(repository: repository, user: job.user) if job.credential_mode == "app"

    for_user(job.user, repository: repository)
  end

  def self.for_user(user, repository: nil)
    raise GithubCredentialsUnavailable, "user must have a github_token" if user.blank? || user.github_token.blank?

    new(repository: repository, user: user, access_token: user.github_token, auth_source: :pat)
  end

  def self.mark_installation_removed!(installation, error)
    installation.update!(removed_at: Time.current) if installation.removed_at.blank?
    message = "[GithubClient] GitHub App installation #{installation.github_installation_id} for #{installation.account_login} detected as removed: #{error.class}: #{error.message}"
    Rails.logger.warn(message)
    if (run = Thread.current[:syrus_current_run])
      JobLog.append!(run: run, chunk: message, kind: "github_installation_removed")
    end
  rescue => e
    Rails.logger.warn("[GithubClient] installation removal audit failed: #{e.message}")
  end

  def initialize(user_arg = nil, user: nil, repository: nil, access_token: nil, installation: nil, auth_source: nil)
    user ||= user_arg
    if user && access_token.nil?
      raise GithubCredentialsUnavailable, "user must have a github_token" if user.github_token.blank?
      access_token = user.github_token
      auth_source = :pat
    end
    raise GithubCredentialsUnavailable, "GitHub token is required" if access_token.blank?

    @user = user
    @repository = repository
    @installation = installation
    @auth_source = auth_source || :pat
    @access_token = access_token
    @client = build_octokit_client
  end

  def build_octokit_client
    Octokit::Client.new(
      access_token: access_token,
      user_agent: USER_AGENT,
      auto_paginate: true,
      connection_options: self.class.connection_options,
      middleware: self.class.middleware_stack(cache_namespace)
    )
  end

  # Faraday middleware stack with conditional-request caching layered
  # on top of Octokit's defaults. ETag / Last-Modified / Cache-Control
  # are respected: a cache hit becomes an If-None-Match request, and
  # 304 Not Modified responses are served from cache without counting
  # against the GH rate limit. Cache is namespaced per user to keep
  # one user's authenticated view from leaking into another's.
  def self.middleware_stack(namespace)
    cache_store = ScopedCache.new(namespace)
    Faraday::RackBuilder.new do |builder|
      # HTTP cache must run BEFORE RaiseError so 304s are converted back
      # to cached 200s and never bubble up as exceptions.
      builder.use Faraday::HttpCache,
        store: cache_store,
        shared_cache: false,
        serializer: Marshal,
        logger: Rails.logger
      # Carry over Octokit's defaults verbatim: redirects, error
      # raising, GH feed parser. None of them take args today.
      Octokit::Default::MIDDLEWARE.handlers.each do |handler|
        builder.use handler.klass
      end
      builder.adapter Octokit::Default::MIDDLEWARE.adapter.klass
    end
  end

  # Wraps a process-local memory store with a per-user key namespace so
  # faraday-http-cache entries from one user can't be served to another. Implements the
  # subset of the cache interface faraday-http-cache calls: read, write,
  # delete.
  class ScopedCache
    STORE = ActiveSupport::Cache::MemoryStore.new(size: 64.megabytes)

    def initialize(namespace)
      @prefix = "github_etag/#{namespace}/".freeze
    end

    def read(key)
      STORE.read(@prefix + key.to_s)
    end

    def write(key, value, opts = {})
      STORE.write(@prefix + key.to_s, value, opts)
    end

    def delete(key)
      STORE.delete(@prefix + key.to_s)
    end
  end

  # Returns Sawyer::Resource enumerable. Includes pull_request items —
  # IngestPolicy filters those.
  def issues_with_label(repo_slug, label, state: "open", since: nil)
    options = { state: state, labels: label }
    options[:since] = since.iso8601 if since.present?
    track_rate_limits { @client.list_issues(repo_slug, **options) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited on #{repo_slug}: #{e.message}")
    raise
  end

  def create_pull_request(repo_slug, base:, head:, title:, body:)
    track_rate_limits { @client.create_pull_request(repo_slug, base, head, title, body) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited on #{repo_slug}: #{e.message}")
    raise
  end

  def open_pull_request_for_head(repo_slug, base:, head:, bypass_cache: false)
    client = -> { bypass_cache ? uncached_client : @client }
    track_rate_limits(response_client: client) do
      client.call.pull_requests(repo_slug, state: "open", base: base, head: head).first
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited looking up #{repo_slug} PR #{head} -> #{base}: #{e.message}")
    raise
  end

  def list_open_pull_requests(repo_slug)
    track_rate_limits { @client.pull_requests(repo_slug, state: "open") }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited listing open PRs on #{repo_slug}: #{e.message}")
    raise
  end

  def create_issue(repo_slug, title:, body:, labels: [])
    track_rate_limits { @client.create_issue(repo_slug, title, body, labels: labels) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited creating issue on #{repo_slug}: #{e.message}")
    raise
  end

  # Uploads a file to the target repo's bug-report-media branch via the
  # GitHub Contents API (Octokit#create_contents). Returns a raw.githubusercontent.com
  # URL that renders inline in GitHub Markdown, or nil on any failure so the
  # caller can fall back gracefully and still file the issue.
  def upload_issue_asset(repo_slug, io:, content_type:, filename:)
    io.rewind if io.respond_to?(:rewind)
    file_body = io.read.b

    branch = "bug-report-media"
    owner, repo_name = repo_slug.split("/", 2)
    ensure_bug_report_branch!(repo_slug, branch)

    path = "bug-report-attachments/#{SecureRandom.uuid}/#{filename}"
    @client.create_contents(
      repo_slug,
      path,
      "Add bug report attachment",
      file_body,
      branch: branch
    )
    "https://raw.githubusercontent.com/#{owner}/#{repo_name}/#{branch}/#{path}"
  rescue => e
    Rails.logger.warn("[GithubClient] upload_issue_asset #{repo_slug}/#{filename} failed: #{e.class}: #{e.message}")
    nil
  end

  def readiness_check!
    track_rate_limits { @client.rate_limit }
    true
  end

  # Closes a PR without merging. Used by the scheduled-task
  # pr_pileup_policy=replace path to retire the previous tick's PR
  # before opening this tick's. Octokit's update_pull_request takes
  # state: "closed" — same endpoint GitHub's web "Close pull request"
  # button uses.
  def close_pull_request(repo_slug, pr_number)
    @client.update_pull_request(repo_slug, pr_number, state: "closed")
    true
  rescue Octokit::NotFound, Octokit::UnprocessableEntity
    true
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited closing #{repo_slug}##{pr_number}: #{e.message}")
    raise
  end

  # Force-updates a branch ref to `sha`, but only while the branch still points
  # at `expected_sha`. This uses git's atomic equivalent of
  # `git push --force-with-lease=<branch>:<expected_sha>`, and exists so a
  # branch can be republished from a commit that is already on the remote (a
  # RunCheckpoint ref) without the workflow's local clone -- workspaces are
  # node-local, so requiring that clone makes the operation depend on which
  # worker happens to run it.
  #
  # Raises RefLeaseFailed when the branch moved since `expected_sha` was
  # observed, so a concurrent push is never silently overwritten.
  class RefLeaseFailed < StandardError; end

  # Marker mixed into a Faraday connection error (failed, timed out, SSL) that
  # was raised by a call GithubClient made to GitHub. The error keeps its class
  # so existing rescues still match.
  module GithubConnectionFailure; end

  def update_branch_ref(repo_slug, branch_name, sha, expected_sha:, source_ref:)
    raise ArgumentError, "repository is required for a leased ref update" unless @repository

    Dir.mktmpdir("syrus-ref-lease") do |path|
      git = GitRunner.new
      git.run("init", "--quiet", path)
      GithubAuthenticatedGit.run(
        repository: @repository, user: @user, git: git, operation_type: "git_update_branch_ref"
      ) do |url|
        git.run("fetch", "--no-tags", url, source_ref, chdir: path)
        fetched_sha = git.run("rev-parse", "FETCH_HEAD", chdir: path).strip
        raise RefLeaseFailed, "#{repo_slug}@#{source_ref} moved away from #{sha.to_s[0, 12]}" unless fetched_sha == sha

        git.run(
          "push", "--force-with-lease=refs/heads/#{branch_name}:#{expected_sha}",
          url, "FETCH_HEAD:refs/heads/#{branch_name}", chdir: path
        )
      end
    rescue GitRunner::GitError => e
      raise unless "#{e.message}\n#{e.output}".match?(/stale info|rejected.*stale/i)

      raise RefLeaseFailed,
            "#{repo_slug}@#{branch_name} moved since #{expected_sha.to_s[0, 12]} was observed (#{e.message})"
    end
    true
  end

  def delete_branch(repo_slug, branch_name)
    # A missing ref is treated as successfully deleted so callers can finish
    # cleanup when GitHub auto-deleted the branch after merge. Octokit's
    # delete_branch catches 404 internally and returns false; a missing ref can
    # also surface as 422.
    attempts = 0

    begin
      deleted = @client.delete_branch(repo_slug, branch_name)
      unless deleted
        Rails.logger.info("[GithubClient] #{@user&.email_address} found #{repo_slug}@#{branch_name} already deleted")
        return true
      end

      true
    rescue Octokit::UnprocessableEntity => e
      # A 422 is ambiguous (GitHub words it as prose); read the ref to learn
      # whether it is gone.
      if branch_absent?(repo_slug, branch_name)
        Rails.logger.info("[GithubClient] #{@user&.email_address} found #{repo_slug}@#{branch_name} already deleted")
        return true
      end

      Rails.logger.warn("[GithubClient] #{@user&.email_address} could not delete #{repo_slug}@#{branch_name} (suppressed): #{e.message}")
      false
    rescue Octokit::TooManyRequests => e
      Rails.logger.warn("[GithubClient] #{@user&.email_address} rate-limited deleting #{repo_slug}@#{branch_name} (suppressed): #{e.message}")
      false
    rescue Octokit::ServerError => e
      if attempts < DELETE_BRANCH_TRANSIENT_RETRY_DELAYS.length
        delay = DELETE_BRANCH_TRANSIENT_RETRY_DELAYS[attempts]
        attempts += 1
        Rails.logger.warn("[GithubClient] #{@user&.email_address} transient failure deleting #{repo_slug}@#{branch_name}: #{e.message}; retrying")
        sleep(delay) unless Rails.env.test?
        retry
      end

      Rails.logger.warn("[GithubClient] #{@user&.email_address} could not delete #{repo_slug}@#{branch_name} after transient GitHub failures (suppressed): #{e.message}")
      false
    end
  end

  # True only when GitHub confirms the branch ref does not exist (404). Any
  # other outcome -- the ref exists, or the read itself failed -- is "not known
  # to be absent".
  def branch_absent?(repo_slug, branch_name)
    track_rate_limits { @client.ref(repo_slug, "heads/#{branch_name}") }
    false
  rescue Octokit::NotFound
    true
  rescue Octokit::Error
    false
  end

  # The authoring user's permission on a repository ("admin", "write", "read"
  # or "none") from GET /repos/:o/:r/collaborators/:user/permission. A 404
  # means the login is not a collaborator the credential can see.
  def collaborator_permission_level(repo_slug, login)
    response = track_rate_limits { @client.permission_level(repo_slug, login) }
    response.permission.to_s.presence || "none"
  rescue Octokit::NotFound
    "none"
  end

  def delete_ref(repo_slug, ref)
    track_rate_limits { @client.delete_ref(repo_slug, ref.delete_prefix("refs/")) }
    true
  rescue Octokit::NotFound, Octokit::UnprocessableEntity
    true
  end

  def merge_pull_request(repo_slug, pr_number, commit_title:, merge_method:, sha: nil)
    options = {
      commit_title: commit_title,
      merge_method: merge_method
    }
    options[:sha] = sha if sha.present?

    track_rate_limits do
      @client.merge_pull_request(
        repo_slug,
        pr_number,
        "",
        **options
      )
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited merging #{repo_slug}##{pr_number}: #{e.message}")
    raise
  end

  def update_pull_request_body(repo_slug, pr_number, body)
    track_rate_limits { @client.update_pull_request(repo_slug, pr_number, body: body) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited updating #{repo_slug}##{pr_number}: #{e.message}")
    raise
  end

  def update_pull_request_metadata(repo_slug, pr_number, title: nil, body: nil)
    attrs = {}
    attrs[:title] = title if title.present?
    attrs[:body] = body if body.present?
    return if attrs.empty?

    track_rate_limits { @client.update_pull_request(repo_slug, pr_number, **attrs) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited updating #{repo_slug}##{pr_number}: #{e.message}")
    raise
  end

  def update_pull_request_base(repo_slug, pr_number, base:)
    track_rate_limits { @client.update_pull_request(repo_slug, pr_number, base: base) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited retargeting #{repo_slug}##{pr_number}: #{e.message}")
    raise
  end

  def fetch_issue(repo_slug, number)
    track_rate_limits { @client.issue(repo_slug, number) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited on #{repo_slug}##{number}: #{e.message}")
    raise
  end

  def issue_comments(repo_slug, issue_number)
    track_rate_limits { @client.issue_comments(repo_slug, issue_number) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited on #{repo_slug}##{issue_number} issue_comments: #{e.message}")
    raise
  end

  # `bypass_cache: true` reaches GitHub directly via a parallel
  # Octokit client that has no faraday-http-cache middleware. Used
  # by the on-demand "Check now" path: GitHub computes PR
  # mergeability lazily, and the conditional-GET 304 cycle can
  # serve stale `mergeable: true` for minutes after the value has
  # actually flipped on GitHub's side. Forcing a fresh body costs
  # one rate-limit token but is the only way to surface the new
  # value reliably. Periodic pollers stay on the cached path.
  def pull_request(repo_slug, pr_number, bypass_cache: false)
    client = -> { bypass_cache ? uncached_client : @client }
    track_rate_limits(response_client: client) { client.call.pull_request(repo_slug, pr_number) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited on #{repo_slug} PR ##{pr_number}: #{e.message}")
    raise
  end

  def mark_api_blocked!(reason)
    rate_limit_subject&.mark_gh_api_blocked!(reason)
  end

  def clear_api_blocked!
    rate_limit_subject&.clear_gh_api_blocked!
  end

  def installation_auth?
    @auth_source == :installation && @installation.present?
  end

  def branch_head_sha(repo_slug, branch)
    client = -> { uncached_client }
    ref = track_rate_limits(response_client: client) { client.call.ref(repo_slug, "heads/#{branch}") }
    ref.object&.sha
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited fetching #{repo_slug}@#{branch}: #{e.message}")
    raise
  end

  def create_branch_at_sha(repo_slug, branch, sha)
    track_rate_limits { @client.create_ref(repo_slug, "refs/heads/#{branch}", sha) }
  end

  def repository_default_branch(repo_slug)
    track_rate_limits { @client.repo(repo_slug) }.default_branch
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited fetching #{repo_slug} default branch: #{e.message}")
    raise
  end

  def commit_tree_sha(repo_slug, ref)
    commit = track_rate_limits { @client.commit(repo_slug, ref) }
    commit.commit.tree.sha
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited fetching #{repo_slug}@#{ref} tree SHA: #{e.message}")
    raise
  end

  # Sync a fork's branch with its upstream via GitHub's merge-upstream API.
  # Returns the Sawyer::Resource ({ merge_type:, base_branch:, message: }).
  # Raises Octokit::Conflict (409) on merge conflict and
  # Octokit::UnprocessableEntity (422) when the repo can't be synced (not a
  # GitHub fork, unknown branch, etc.).
  def merge_upstream(repo_slug, branch)
    track_rate_limits { @client.post("repos/#{repo_slug}/merge-upstream", branch: branch) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user&.email_address} rate-limited on #{repo_slug} merge-upstream: #{e.message}")
    raise
  end

  def pull_request_diff(repo_slug, pr_number)
    track_rate_limits do
      @client.get(
        "repos/#{repo_slug}/pulls/#{pr_number}",
        accept: "application/vnd.github.v3.diff"
      ).to_s
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited on #{repo_slug} PR ##{pr_number} diff: #{e.message}")
    raise
  end

  def repository_info(repo_slug_or_id)
    repo = track_rate_limits { @client.repository(repo_slug_or_id) }
    {
      canonical_slug: repo.full_name,
      default_branch: repo.default_branch
    }
  end

  def repository_branches(repo_slug)
    track_rate_limits { @client.branches(repo_slug) }.map do |branch|
      {
        name: branch.name,
        sha: branch.commit&.sha
      }
    end
  end

  def repository_commits(repo_slug, default_branch:, limit: 10)
    track_rate_limits do
      @client.get(
        "repos/#{repo_slug}/commits",
        sha: default_branch,
        per_page: limit
      )
    end.map do |commit|
      {
        sha: commit.sha,
        subject: commit.commit&.message.to_s.lines.first.to_s.strip
      }
    end
  end

  # Bare Octokit client — Octokit defaults only, NO faraday-http-cache.
  # Memoized so we don't rebuild the Faraday stack on every call. Same
  # token + user-agent as @client.
  def uncached_client
    @uncached_client ||= Octokit::Client.new(
      access_token: @access_token,
      user_agent: USER_AGENT,
      auto_paginate: true,
      connection_options: self.class.connection_options
    )
  end

  # PR conversation-tab comments. GitHub's `since` filter is honored
  # server-side here.
  def pr_issue_comments(repo_slug, pr_number, since: nil)
    options = {}
    options[:since] = since.utc.iso8601 if since
    track_rate_limits { @client.issue_comments(repo_slug, pr_number, options) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug} PR ##{pr_number} issue_comments: #{e.message}")
    raise
  end

  # Inline (line-anchored) review comments. Octokit's pull_request_comments
  # endpoint doesn't accept `since`, so filter client-side.
  def pr_review_comments(repo_slug, pr_number, since: nil)
    comments = track_rate_limits { @client.pull_request_comments(repo_slug, pr_number) }
    return comments unless since
    comments.select { |c| c.created_at && c.created_at > since }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug} PR ##{pr_number} review_comments: #{e.message}")
    raise
  end

  # The "Approve / Request changes / Comment" wrapper rows. Used to detect
  # APPROVED state as a soft-stop signal for the feedback loop.
  def pr_reviews(repo_slug, pr_number)
    track_rate_limits { @client.pull_request_reviews(repo_slug, pr_number) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug} PR ##{pr_number} reviews: #{e.message}")
    raise
  end

  # Files a PR review under whichever identity owns the token on this
  # client (operator's PAT or the GitHub App installation). Used by
  # Job::ApprovalPropagator to propagate Syrus-side approval onto the
  # PR so branch-protection rules requiring an approving review pass
  # at merge time. event is "APPROVE", "REQUEST_CHANGES", or "COMMENT".
  def create_pr_review(repo_slug, pr_number, event:, body: nil)
    track_rate_limits do
      @client.create_pull_request_review(
        repo_slug,
        pr_number,
        { event: event, body: body }.compact
      )
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user&.email_address} rate-limited reviewing #{repo_slug}##{pr_number}: #{e.message}")
    raise
  end

  # Dismisses a previously-filed PR review (e.g. when the operator
  # unapproves in the Syrus UI). GitHub requires a dismissal message.
  def dismiss_pr_review(repo_slug, pr_number, review_id, message: "Dismissed by Syrus")
    track_rate_limits do
      @client.dismiss_pull_request_review(repo_slug, pr_number, review_id, message)
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user&.email_address} rate-limited dismissing #{repo_slug}##{pr_number} review: #{e.message}")
    raise
  end

  def pr_commits(repo_slug, pr_number)
    track_rate_limits { @client.pull_request_commits(repo_slug, pr_number) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug} PR ##{pr_number} commits: #{e.message}")
    raise
  end

  # All check runs for a commit SHA whose conclusion is a "failed-ish"
  # state (failure, timed_out, action_required, stale). Returns an
  # array of { name:, conclusion:, summary:, log:, html_url: } hashes —
  # just what Prompts::CiFailure needs. In-progress / queued / pending
  # checks are intentionally excluded; we only act on completed
  # failures so the agent isn't reacting to a half-finished run.
  # "cancelled" is intentionally excluded: a cancelled job provides no
  # signal about code correctness and is treated as inconclusive, not
  # broken.
  FAILED_CONCLUSIONS = %w[failure timed_out action_required stale].freeze
  INCONCLUSIVE_CONCLUSIONS = %w[cancelled].freeze
  ACTIONS_JOB_LOG_MAX_BYTES = 1.megabyte
  ACTIONS_INFRA_SETUP_STEP_NAMES = [
    "Set up job",
    "Prepare workflow directory",
    "Prepare all required actions",
    "Complete job"
  ].freeze

  def failed_check_runs_for(repo_slug, sha)
    runs = track_rate_limits { @client.check_runs_for_ref(repo_slug, sha) }
    Array(runs.check_runs).select { |cr| cr.status == "completed" && FAILED_CONCLUSIONS.include?(cr.conclusion) }.map do |cr|
      {
        name: cr.name,
        conclusion: cr.conclusion,
        summary: cr.output&.summary,
        log: cr.output&.text,
        html_url: cr.html_url
      }
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug}@#{sha} check_runs: #{e.message}")
    raise
  end

  # Every check run on +sha+, without fetching any logs. Each entry carries
  # the GitHub Actions job id when the check is an Actions job -- the handle
  # #ci_job_log needs -- and the check's own output text, which is the only
  # log a non-Actions check app publishes.
  def ci_checks_for(repo_slug, sha)
    runs = Array(track_rate_limits { @client.check_runs_for_ref(repo_slug, sha) }.check_runs)
    runs.map do |check_run|
      normalized_check_run(check_run).merge(
        actions_job_id: actions_job_id_from_url(check_run.html_url),
        output_text: check_run.output&.text.to_s.presence
      ).compact
    end
  end

  # The raw log of one GitHub Actions job, capped at ACTIONS_JOB_LOG_MAX_BYTES,
  # or nil when GitHub has none (expired, never produced, or unreadable).
  def ci_job_log(repo_slug, actions_job_id)
    actions_job_log_for(repo_slug, actions_job_id)
  end

  # Fetches all check runs for a SHA in one API call and returns both a summary
  # and detailed failure info. Used by PollPullRequestJob to update the cached
  # pr_checks_state on the Job (for LandingQueueProcessor) and collect failure
  # details for ci_failure workflows.
  #
  # Returns: { pending?: bool, any_failed?: bool, all_passed?: bool, failed_checks: [...], completed_checks: [...], pending_checks: [...] }
  # failed_checks entries: { name:, conclusion:, summary:, log:, html_url: }
  def check_runs_detail_for(repo_slug, sha)
    runs = Array(track_rate_limits { @client.check_runs_for_ref(repo_slug, sha) }.check_runs)
    return { pending?: false, any_failed?: false, all_passed?: false, failed_checks: [], completed_checks: [], pending_checks: [] } if runs.empty?

    pending = runs.any? { |cr| cr.status != "completed" }
    completed_runs = runs.select { |cr| cr.status == "completed" }
    failed_runs = runs.select { |cr| cr.status == "completed" && FAILED_CONCLUSIONS.include?(cr.conclusion) }
    any_failed = failed_runs.any?
    all_passed = !pending && runs.all? { |cr| PASSING_CONCLUSIONS.include?(cr.conclusion) }
    completed_checks = completed_runs.map { |cr| normalized_check_run(cr) }
    pending_checks = runs.reject { |cr| cr.status == "completed" }.map { |cr| normalized_check_run(cr) }
    failed_checks = failed_runs.map do |cr|
      check = normalized_check_run(cr).merge(log: cr.output&.text)
      check.merge(actions_failure_metadata_for(repo_slug, cr))
    end
    # An Actions job GitHub refused to start (failed account payments, an
    # exhausted spending limit) is reported as a failed check, but it ran
    # nothing, so it says nothing about the change. It is inconclusive: it
    # neither fails the checks (no CI repair, no failing gate) nor passes them.
    not_started_checks, failed_checks = failed_checks.partition { |check| check[:failure_kind] == "ci_not_started" }
    any_failed = failed_checks.any?
    all_passed &&= not_started_checks.empty?

    {
      pending?: pending,
      any_failed?: any_failed,
      all_passed?: all_passed,
      failed_checks: failed_checks,
      not_started_checks: not_started_checks,
      completed_checks: completed_checks,
      pending_checks: pending_checks
    }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug}@#{sha} check_runs_detail: #{e.message}")
    raise
  end

  # Summarizes check run state for a commit SHA. Returns a hash:
  #   { any?: bool, pending?: bool, any_failed?: bool, any_cancelled?: bool, all_passed?: bool }
  # Used by PollMainBranchHealthJob to classify default-branch CI health.
  # "pending" means at least one check is still queued or in_progress.
  # "any_failed?" is true when any completed check has a FAILED_CONCLUSIONS value.
  # "any_cancelled?" is true when any completed check has conclusion "cancelled".
  # "all_passed?" is true when every check is completed with a passing conclusion.
  PASSING_CONCLUSIONS = %w[success neutral skipped].freeze

  def check_runs_summary_for(repo_slug, sha)
    runs = Array(track_rate_limits { @client.check_runs_for_ref(repo_slug, sha) }.check_runs)
    return { any?: false, pending?: false, any_failed?: false, any_cancelled?: false, all_passed?: false, failed_checks: [] } if runs.empty?

    summarize_check_runs(runs, repo_slug:)
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug}@#{sha} check_runs_summary: #{e.message}")
    raise
  end

  def main_branch_check_runs_summary_for(repo_slug, sha)
    runs = Array(track_rate_limits { @client.check_runs_for_ref(repo_slug, sha) }.check_runs)
    return { any?: false, pending?: false, any_failed?: false, any_cancelled?: false, all_passed?: false, failed_checks: [] } if runs.empty?

    summarize_check_runs(filter_main_branch_check_runs(repo_slug, sha, runs), repo_slug:)
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug}@#{sha} main_branch_check_runs_summary: #{e.message}")
    raise
  end

  # Returns { number:, url: } of the first OPEN PR that claims to close
  # this issue ("Closes #N" / "Fixes #N" / "Resolves #N" in the body, or
  # the manual GitHub "Linked issues" UI), or nil if there isn't one.
  # Used by InputSources::Github to detect the case where a human (or a
  # prior Syrus run we lost track of) already opened a PR for the
  # issue — so we don't pile a duplicate Syrus PR on top of it.
  #
  # GraphQL is the right tool here: `closedByPullRequestsReferences`
  # is the authoritative reverse of "this PR closes #N", with no
  # false positives from prose mentions. `includeClosedPrs: false`
  # filters merged/closed PRs at the API layer.
  def linked_open_pr_for_issue(repo_slug, issue_number)
    owner, name = repo_slug.split("/", 2)
    query = <<~GQL
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          issue(number: $number) {
            closedByPullRequestsReferences(first: 5, includeClosedPrs: false) {
              nodes { number url state }
            }
          }
        }
      }
    GQL
    body = { query: query, variables: { owner: owner, name: name, number: issue_number } }
    result = track_rate_limits { @client.post("/graphql", body.to_json) }
    # Sawyer preserves the GraphQL camelCase keys verbatim — access via
    # method-missing on that name. dig with the symbol is the safest
    # null-tolerant traversal.
    nodes = result.to_h.dig(:data, :repository, :issue, :closedByPullRequestsReferences, :nodes)
    return nil unless nodes
    pr = nodes.find { |n| (n[:state] || n["state"]).to_s == "OPEN" }
    return nil unless pr
    { number: pr[:number] || pr["number"], url: pr[:url] || pr["url"] }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug}##{issue_number} linked-PR lookup: #{e.message}")
    raise
  end

  def linked_open_prs_for_issues(repo_slug, issue_numbers)
    numbers = Array(issue_numbers).filter_map { |number| Integer(number, exception: false) }.select(&:positive?).uniq
    return {} if numbers.empty?

    owner, name = repo_slug.split("/", 2)
    variables = { owner: owner, name: name }
    issue_fields = numbers.each_with_index.map do |number, index|
      variable = "issue#{index}"
      variables[variable.to_sym] = number
      <<~GQL
        #{variable}: issue(number: $#{variable}) {
          closedByPullRequestsReferences(first: 5, includeClosedPrs: false) {
            nodes { number url state }
          }
        }
      GQL
    end.join("\n")
    issue_variables = numbers.each_index.map { |index| "$issue#{index}: Int!" }.join(", ")
    query = <<~GQL
      query($owner: String!, $name: String!, #{issue_variables}) {
        repository(owner: $owner, name: $name) {
          #{issue_fields}
        }
      }
    GQL
    body = { query: query, variables: variables }
    result = track_rate_limits { @client.post("/graphql", body.to_json) }
    # Sawyer preserves the GraphQL camelCase keys verbatim — access via
    # method-missing on that name. dig with the symbol is the safest
    # null-tolerant traversal.
    repository = result.to_h.dig(:data, :repository) || {}
    numbers.each_with_index.each_with_object({}) do |(number, index), linked|
      nodes = repository.dig(:"issue#{index}", :closedByPullRequestsReferences, :nodes)
      next unless nodes

      pr = nodes.find { |node| (node[:state] || node["state"]).to_s == "OPEN" }
      next unless pr

      linked[number] = { number: pr[:number] || pr["number"], url: pr[:url] || pr["url"] }
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug} linked-PR lookup: #{e.message}")
    raise
  end

  # Returns { branches: [...names], default_branch: "main" } or raises.
  def repo_branches(repo_slug)
    repo     = track_rate_limits { @client.repo(repo_slug) }
    branches = track_rate_limits { @client.branches(repo_slug) }.map(&:name)
    { branches: branches, default_branch: repo.default_branch }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug} branches: #{e.message}")
    raise
  end

  # Returns [{ login:, permission: "read"|"write"|"admin" }, ...] for every
  # collaborator on the repo (direct, outside, or team-inherited — GitHub's
  # `affiliation: "all"` default). `permission` collapses GitHub's five-tier
  # permissions hash (pull/triage/push/maintain/admin) down to the three
  # tiers RepositoryMembership::ROLES uses: admin -> "admin", push/maintain
  # -> "write", pull/triage -> "read". Used by GithubPermissionSyncer to
  # compare against Syrus's own role tiers.
  def collaborator_permissions(repo_slug)
    track_rate_limits { @client.collaborators(repo_slug) }.map do |collaborator|
      { login: collaborator.login, permission: collaborator_permission_tier(collaborator) }
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited listing collaborators on #{repo_slug}: #{e.message}")
    raise
  end

  # Returns { user: "login", orgs: ["org1", "org2"] } — the authenticated
  # user's login plus all org logins they belong to, sorted.
  def accessible_owners
    login = track_rate_limits { @client.user }.login
    orgs  = track_rate_limits { @client.organizations }.map(&:login).sort
    { user: login, orgs: orgs }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited on accessible_owners: #{e.message}")
    raise
  end

  # Just the authenticated credential's own GitHub login — cheaper than
  # accessible_owners when the caller only needs identity, e.g.
  # Job::ApprovalPropagator comparing the approving user's real login
  # against a PR's author login.
  def authenticated_login
    track_rate_limits { @client.user }.login
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user&.email_address} rate-limited resolving authenticated_login: #{e.message}")
    raise
  end

  # All open or closed issues for a repo (no label filter). Pull requests are
  # excluded — GitHub's issues endpoint returns them too when their state
  # matches. Results are sorted by updated_at desc (GitHub default).
  def list_all_issues(repo_slug, state: "open", since: nil)
    options = { state: state }
    options[:since] = since.iso8601 if since.present?
    track_rate_limits { @client.list_issues(repo_slug, **options) }
      .reject { |i| i.respond_to?(:pull_request) && i.pull_request }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited listing issues on #{repo_slug}: #{e.message}")
    raise
  end

  def list_issues_for_triage(repo_slug, state: "open", label: nil, limit: 20)
    options = { state: state, per_page: limit }
    options[:labels] = label if label.present?
    track_rate_limits { @client.get("repos/#{repo_slug}/issues", options) }
      .reject { |i| i.respond_to?(:pull_request) && i.pull_request }
      .first(limit)
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited listing triage issues on #{repo_slug}: #{e.message}")
    raise
  end

  def list_pull_requests_for_triage(repo_slug, state: "open", limit: 20)
    list_state = state == "merged" ? "closed" : state
    pulls = if state == "merged"
      list_merged_pull_requests_for_triage(repo_slug, limit: limit)
    else
      triage_pull_request_page(repo_slug, state: list_state, limit: limit)
    end
    pulls = pulls.reject { |pull| pull.merged_at.present? } if state == "closed"

    pulls.first(limit).map do |pull|
      track_rate_limits { @client.pull_request(repo_slug, pull.number) }
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited listing triage PRs on #{repo_slug}: #{e.message}")
    raise
  end

  # The ingestion classifier only needs the fields returned by GitHub's list
  # endpoint. Keeping that scan separate avoids fetching every PR again merely
  # to build its recent-merge context.
  def list_merged_pull_requests_for_triage(repo_slug, limit: 20)
    merged_pull_requests_for_triage(repo_slug, limit: limit)
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited listing merged triage PRs on #{repo_slug}: #{e.message}")
    raise
  end

  def add_issue_comment(repo_slug, issue_number, body, on_behalf_of: nil)
    body = BotIdentity.prefix_comment(body, on_behalf_of: on_behalf_of)
    track_rate_limits { @client.add_comment(repo_slug, issue_number, body) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited adding comment on #{repo_slug}##{issue_number}: #{e.message}")
    raise
  end

  def update_issue_comment(repo_slug, comment_id, body)
    track_rate_limits { @client.update_comment(repo_slug, comment_id, body) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited updating comment #{comment_id} on #{repo_slug}: #{e.message}")
    raise
  end

  def close_issue(repo_slug, issue_number)
    track_rate_limits { @client.close_issue(repo_slug, issue_number) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited closing #{repo_slug}##{issue_number}: #{e.message}")
    raise
  end

  def add_label_to_issue(repo_slug, issue_number, label)
    track_rate_limits { @client.add_labels_to_an_issue(repo_slug, issue_number, [ label ]) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited adding label on #{repo_slug}##{issue_number}: #{e.message}")
    raise
  end

  # Returns sorted repo metadata for the given owner. owner_type "user" fetches
  # the authenticated user's own repos; anything else fetches org repos.
  def owner_repos(owner, owner_type:)
    repos = if owner_type == "user"
      track_rate_limits { @client.repos(nil, type: "owner") }
    else
      track_rate_limits { @client.org_repos(owner) }
    end
    repos.map { |repo| owner_repo_json(repo) }.sort_by { |repo| repo[:name].to_s.downcase }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited on #{owner} repos: #{e.message}")
    raise
  end

  def list_tags(repo_slug, pattern: nil)
    tags = track_rate_limits { @client.tags(repo_slug) }.map do |tag|
      {
        name: tag.name.to_s,
        sha: tag.commit&.sha.to_s.presence
      }
    end

    return tags unless pattern.present?

    tags.select { |tag| tag_matches_pattern?(tag[:name], pattern) }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} rate-limited listing tags on #{repo_slug}: #{e.message}")
    raise
  end

  # Returns { ahead:, behind: } -- how many commits `head` has that `base`
  # does not (ahead), and how many commits `base` has that `head` does not
  # (behind) -- from GitHub's compare summary alone. Unlike #compare_commits,
  # this issues a single, unpaginated request: the counts are already on
  # the first page and do not require walking every commit. Raises
  # Octokit::NotFound when base or head is unknown to GitHub.
  def compare_divergence(repo_slug, base, head)
    result = track_rate_limits { @client.get("repos/#{repo_slug}/compare/#{base}...#{head}") }
    { ahead: result.ahead_by.to_i, behind: result.behind_by.to_i }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug} compare #{base}...#{head}: #{e.message}")
    raise
  end

  # Whether GitHub itself sees `head` ahead of `base`, i.e. whether a pull
  # request between them could be created. Asked of GitHub deliberately: it is
  # the system that accepts or refuses the PR, so a mirror's answer would not do.
  def head_ahead_of_base?(repo_slug, base, head)
    compare_divergence(repo_slug, base, head)[:ahead].positive?
  end

  # Returns { commits: [...], merge_base_sha: "abc", truncated: bool } for
  # commits that are on `head` but not yet in `base`. Each commit entry has
  # :sha, :short_sha, :message (first line), and :date. Commits are returned
  # newest-first. GitHub's compare API lists at most 250 commits; `truncated`
  # says the list is incomplete (compared against `total_commits`, which
  # GitHub still reports in full even when `commits` is capped). Returns
  # Octokit::NotFound when either revision does not exist.
  def compare_commits(repo_slug, base, head)
    result = track_rate_limits { @client.compare(repo_slug, base, head) }
    commits = Array(result.commits).map { |c|
      {
        sha:       c.sha,
        short_sha: c.sha[0, 7],
        message:   c.commit.message.lines.first&.strip || "",
        date:      c.commit.committer.date
      }
    }.reverse
    truncated = result.respond_to?(:total_commits) && result.total_commits.to_i > commits.size
    { commits: commits, merge_base_sha: result.merge_base_commit.sha, status: result.status.to_s.presence, truncated: truncated }
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited on #{repo_slug} compare #{base}...#{head}: #{e.message}")
    raise
  end

  # Commits reachable from one ref, newest-first. This is deliberately a
  # single page: callers use it for bounded history displays, including refs
  # whose orphan history cannot be read through GitHub's compare endpoint.
  def commits_for(repo_slug, ref, limit: 50)
    commits = track_rate_limits { @client.get("repos/#{repo_slug}/commits", sha: ref, per_page: limit) }
    Array(commits).first(limit).map do |commit|
      {
        sha: commit.sha,
        message: commit.commit.message.lines.first&.strip || "",
        date: commit.commit.committer.date
      }
    end
  rescue Octokit::TooManyRequests => e
    Rails.logger.warn("[GithubClient] rate-limited listing commits on #{repo_slug} at #{ref}: #{e.message}")
    raise
  end

  def workspace_files(repo_slug, revision, paths, include_last_modified:)
    owner, name = repo_slug.split("/", 2)
    variables = { owner: owner, name: name }
    blob_fields = paths.each_with_index.map do |path, index|
      variables[:"expression#{index}"] = "#{revision}:#{path}"
      "blob#{index}: object(expression: $expression#{index}) { ... on Blob { byteSize isBinary isTruncated oid text } }"
    end.join("\n")
    history_fields = if include_last_modified
      variables[:revision] = revision
      paths.each_with_index.map do |path, index|
        variables[:"path#{index}"] = path
        "history#{index}: history(first: 1, path: $path#{index}) { nodes { authoredDate } }"
      end.join("\n")
    end
    declarations = paths.each_index.flat_map do |index|
      [ "$expression#{index}: String!", ("$path#{index}: String!" if include_last_modified) ]
    end.compact.join(", ")
    revision_declaration = include_last_modified ? ", $revision: GitObjectID!" : ""
    history_query = include_last_modified ? "revision: object(oid: $revision) { ... on Commit { #{history_fields} } }" : ""
    query = <<~GQL
      query($owner: String!, $name: String!#{revision_declaration}, #{declarations}) {
        repository(owner: $owner, name: $name) {
          #{blob_fields}
          #{history_query}
        }
      }
    GQL
    result = track_rate_limits { @client.post("/graphql", { query: query, variables: variables }.to_json) }
    repository = result.to_h.dig(:data, :repository) || {}
    commit = repository.dig(:revision) || {}
    paths.each_with_index.to_h do |path, index|
      [ path, { blob: repository[:"blob#{index}"], authored_at: commit.dig(:"history#{index}", :nodes, 0, :authoredDate) } ]
    end
  end

  # The commit SHA `ref` (a branch, tag, or SHA) points at. Raises
  # Octokit::NotFound when GitHub does not know the ref -- unlike most readers
  # here, absence is not folded into nil, because callers must tell an unknown
  # ref apart from a failure to look.
  def commit_sha_for(repo_slug, ref)
    track_rate_limits { @client.commit(repo_slug, ref) }.sha
  end

  # Every entry in the tree of `commit_sha`, recursively:
  # { entries: [{ path:, type:, mode:, size:, sha: }], truncated: bool }.
  # `type` is GitHub's: "blob" (files and symlinks, told apart by `mode`
  # 120000), "commit" (submodules), "tree" (directories). Raises
  # Octokit::NotFound for an unknown commit.
  def commit_tree_entries(repo_slug, commit_sha)
    tree_sha = commit_tree_sha(repo_slug, commit_sha)
    tree = track_rate_limits { @client.tree(repo_slug, tree_sha, recursive: 1) }
    entries = Array(tree.tree).map do |item|
      { path: item.path, type: item.type, mode: item.mode, size: item[:size]&.to_i, sha: item.sha }
    end
    { entries: entries, truncated: tree.truncated == true }
  end

  # Direct children of a directory at a commit. Walking non-recursive tree
  # objects avoids GitHub's cap on recursive tree responses.
  def commit_tree_children(repo_slug, commit_sha, path)
    tree_sha = commit_tree_sha(repo_slug, commit_sha)
    path.to_s.split("/").reject(&:empty?).each do |segment|
      tree = track_rate_limits { @client.tree(repo_slug, tree_sha) }
      child = Array(tree.tree).find { |item| item.path == segment && item.type == "tree" }
      return nil unless child

      tree_sha = child.sha
    end

    tree = track_rate_limits { @client.tree(repo_slug, tree_sha) }
    prefix = path.present? ? "#{path}/" : ""
    entries = Array(tree.tree).map do |item|
      { path: prefix + item.path, type: item.type, mode: item.mode, size: item[:size]&.to_i, sha: item.sha }
    end
    { entries: entries, truncated: tree.truncated == true }
  end

  # Raw bytes of the file at `path` at `ref`: { bytes:, size:, sha: }, or nil
  # when the path is not a file there. Files over the contents API's 1 MB
  # inline limit come back without content; those are fetched through the
  # git blob API instead of being returned empty. Raises Octokit::NotFound
  # when the ref itself is unknown (message "No commit found for the ref"), and
  # when the commit cannot be reached at all (repository access lost).
  def file_bytes_at(repo_slug, path, ref)
    result = begin
      track_rate_limits { @client.contents(repo_slug, path: path, ref: ref) }
    rescue Octokit::NotFound
      # GitHub says a plain "Not Found" for a missing file, an unknown ref and
      # a repository these credentials cannot see. Only the first is a missing
      # file: confirm the commit is reachable (raises Octokit::NotFound if not).
      commit_tree_sha(repo_slug, ref)
      return nil
    end
    return nil unless result.respond_to?(:type) && result.type == "file"

    content = result.content.to_s
    if result.encoding == "none" || (content.empty? && result.size.to_i.positive?)
      content = track_rate_limits { @client.blob(repo_slug, result.sha) }.content.to_s
    end
    { bytes: Base64.decode64(content), size: result.size.to_i, sha: result.sha }
  end

  # Files `head` changed since its merge base with `base` (GitHub compare is
  # three-dot): { files: [{ path:, previous_path:, status:, additions:,
  # deletions:, patch: }], truncated: bool }. GitHub lists at most 300 files;
  # `truncated` says the list is incomplete. Raises Octokit::NotFound for an
  # unknown revision.
  def compare_file_changes(repo_slug, base, head)
    result = track_rate_limits { @client.compare(repo_slug, base, head) }
    files = Array(result.files).map do |file|
      {
        path: file.filename,
        previous_path: file.respond_to?(:previous_filename) ? file.previous_filename : nil,
        status: file.status,
        additions: file.additions.to_i,
        deletions: file.deletions.to_i,
        patch: file.respond_to?(:patch) ? file.patch : nil
      }
    end
    { files: files, truncated: files.size >= 300 }
  end

  private

  def owner_repo_json(repo)
    fork = repo.fork == true
    parent = fork ? repo_fork_parent(repo) : nil

    {
      name: repo.name,
      github_repository_id: repo.id,
      github_owner_id: repo.owner&.id,
      fork: fork,
      parent_full_name: parent&.full_name,
      parent_default_branch: parent&.default_branch
    }
  end

  # The list/org repos endpoints Octokit's #repos and #org_repos hit don't
  # always include `parent` (it's populated reliably only on a single-repo
  # fetch), so we only pay for the extra call when the repo is actually a
  # fork and the list response omitted it.
  def repo_fork_parent(repo)
    return repo.parent if repo.respond_to?(:parent) && repo.parent

    full_name = repo.full_name.presence || (repo.owner&.login && repo.name && "#{repo.owner.login}/#{repo.name}")
    return nil if full_name.blank?

    track_rate_limits { @client.repository(full_name) }.parent
  rescue StandardError => e
    Rails.logger.warn("[GithubClient] #{@user.email_address} could not resolve fork parent for #{full_name}: #{e.message}")
    nil
  end

  # A failed Actions job GitHub never started (see #actions_job_not_started?)
  # counts as inconclusive, like a cancelled one: it ran nothing, so it must
  # not mark the branch broken.
  def summarize_check_runs(runs, repo_slug: nil)
    return { any?: false, pending?: false, any_failed?: false, any_cancelled?: false, all_passed?: false, failed_checks: [] } if runs.empty?

    pending = runs.any? { |cr| cr.status != "completed" }
    failed_runs = runs.select { |cr| cr.status == "completed" && FAILED_CONCLUSIONS.include?(cr.conclusion) }
    not_started_runs = repo_slug ? failed_runs.select { |cr| actions_check_run_not_started?(repo_slug, cr) } : []
    failed_runs -= not_started_runs
    cancelled_runs = runs.select { |cr| cr.status == "completed" && INCONCLUSIVE_CONCLUSIONS.include?(cr.conclusion) } + not_started_runs
    any_failed = failed_runs.any?
    any_cancelled = cancelled_runs.any?
    all_passed = !pending && runs.all? { |cr| PASSING_CONCLUSIONS.include?(cr.conclusion) }
    failed_checks = failed_runs.map do |cr|
      {
        name: cr.name.to_s,
        conclusion: cr.conclusion.to_s,
        summary: cr.output&.summary.to_s.presence,
        log: cr.output&.text.to_s.presence,
        url: cr.html_url.to_s.presence,
        html_url: cr.html_url.to_s.presence
      }.compact
    end

    {
      any?: true, pending?: pending, any_failed?: any_failed, any_cancelled?: any_cancelled, all_passed?: all_passed,
      failed_checks: failed_checks, not_started_checks: not_started_runs.map { |cr| normalized_check_run(cr) }
    }
  end

  # Only an Actions check with no output of its own can be a job GitHub never
  # started, so only those cost the extra job lookup.
  def actions_check_run_not_started?(repo_slug, check_run)
    return false unless github_actions_check_run?(check_run) && check_run.output&.summary.to_s.empty?

    job_id = actions_job_id_from_url(check_run.html_url)
    return false unless job_id

    job = track_rate_limits { @client.get("/repos/#{repo_slug}/actions/jobs/#{job_id}") }
    actions_job_not_started?(check_run: check_run, job: job)
  rescue Octokit::Forbidden, Octokit::NotFound, Octokit::Unauthorized => e
    Rails.logger.warn("[GithubClient] could not inspect Actions job #{repo_slug}/#{job_id}: #{e.message}")
    false
  end

  def normalized_check_run(check_run)
    {
      name: check_run.name.to_s,
      status: check_run.status.to_s,
      conclusion: check_run.conclusion.to_s,
      summary: check_run.output&.summary.to_s.presence,
      url: check_run.html_url.to_s.presence,
      html_url: check_run.html_url.to_s.presence,
      app_slug: check_run.app&.slug.to_s.presence
    }.compact
  end

  def filter_main_branch_check_runs(repo_slug, sha, runs)
    return runs unless runs.any? { |run| github_actions_check_run?(run) }

    workflow_events_by_run_id = actions_workflow_events_by_run_id_for_sha(repo_slug, sha)
    return runs unless workflow_events_by_run_id

    runs.select do |run|
      next true unless github_actions_check_run?(run)

      run_id = actions_run_id_from_url(run.html_url)
      next true unless run_id

      workflow_event = workflow_events_by_run_id[run_id]
      next true if workflow_event.blank?

      workflow_event == "push"
    end
  end

  def github_actions_check_run?(run)
    run.app&.slug.to_s == "github-actions"
  end

  def collaborator_permission_tier(collaborator)
    permissions = collaborator.permissions
    return "admin" if permissions&.admin
    return "write" if permissions&.push || permissions&.maintain
    "read"
  end

  def actions_workflow_events_by_run_id_for_sha(repo_slug, sha)
    response = track_rate_limits do
      @client.repository_workflow_runs(repo_slug, head_sha: sha, per_page: 100)
    end
    Array(response.workflow_runs).to_h { |run| [ run.id.to_i, run.event.to_s ] }
  rescue Octokit::NotFound, Octokit::Forbidden, Octokit::Unauthorized => e
    Rails.logger.warn("[GithubClient] could not inspect Actions workflow runs for #{repo_slug}@#{sha}: #{e.message}")
    nil
  end

  def actions_failure_metadata_for(repo_slug, check_run)
    job_id = actions_job_id_from_url(check_run.html_url)
    return {} unless job_id

    job = track_rate_limits { @client.get("/repos/#{repo_slug}/actions/jobs/#{job_id}") }
    failed_steps = Array(job.steps).select { |step| step.conclusion.to_s == "failure" }
    failed_step_names = failed_steps.map { |step| step.name.to_s }
    metadata = {
      actions_job_id: job_id,
      actions_failed_steps: failed_step_names
    }

    if actions_job_not_started?(check_run: check_run, job: job)
      metadata[:failure_kind] = "ci_not_started"
      metadata[:failure_summary] = "GitHub Actions did not start this job, so it ran nothing."
    elsif actions_infrastructure_failure?(check_run: check_run, job: job, failed_step_names: failed_step_names)
      metadata[:failure_kind] = "ci_infrastructure"
      metadata[:failure_summary] = "GitHub Actions infrastructure failed before repository tests ran."
    else
      metadata[:log] = actions_job_log_for(repo_slug, job_id)
    end

    metadata.compact
  rescue Octokit::Forbidden => e
    # A public repository's Actions jobs are readable by anyone, so a missing
    # "Actions: read" permission only shows up on private ones. Say so, rather
    # than leaving the check looking like it simply had no output.
    Rails.logger.warn("[GithubClient] could not inspect Actions job #{repo_slug}/#{job_id}: #{e.message}")
    { actions_access: "forbidden" }
  rescue Octokit::NotFound, Octokit::Unauthorized => e
    Rails.logger.warn("[GithubClient] could not inspect Actions job #{repo_slug}/#{job_id}: #{e.message}")
    {}
  end

  def actions_job_id_from_url(url)
    url.to_s[%r{/actions/runs/\d+/job/(\d+)}, 1]&.to_i
  end

  def actions_run_id_from_url(url)
    url.to_s[%r{/actions/runs/(\d+)}, 1]&.to_i
  end

  # GitHub's Actions job-logs endpoint 302s to a short-lived, pre-signed
  # Azure Blob Storage URL. Octokit's default FollowRedirects middleware
  # auto-follows that redirect but, as a cross-host anti-leak measure,
  # overwrites the Authorization header with the literal string "dummy"
  # instead of removing it (see octokit/middleware/follow_redirects.rb).
  # Azure rejects any Authorization header alongside a SAS-signed query
  # string with 400 Bad Request, so every fetch through @client.get failed
  # (100% of PollPullRequestJob CI-failure-log fetches, per production logs).
  # Fetch the redirect ourselves with a connection that has no
  # redirect-following middleware, then hit the blob URL with no auth
  # headers at all.
  def actions_job_log_for(repo_slug, job_id)
    response = actions_job_logs_response(repo_slug, job_id)
    persist_rate_limit_headers!(response.headers)
    record_api_usage!(headers: response.headers, status: response.status, rate_limited: false, operation: "actions_job_log", repo_slug: repo_slug)

    case response.status
    when 200
      response.body.to_s.presence&.safe_byteslice(0, ACTIONS_JOB_LOG_MAX_BYTES)
    when 301, 302, 307
      fetch_actions_job_log_blob(response.headers["location"])
    else
      Rails.logger.warn("[GithubClient] could not fetch Actions job log #{repo_slug}/#{job_id}: HTTP #{response.status}")
      nil
    end
  rescue Faraday::Error => e
    Rails.logger.warn("[GithubClient] could not fetch Actions job log #{repo_slug}/#{job_id}: #{e.message}")
    nil
  end

  # This bypasses track_rate_limits (see actions_job_logs_connection), so it
  # has to redo that helper's 401-triggers-a-token-refresh behavior itself —
  # otherwise a stale installation token would permanently 401 every log
  # fetch for the rest of this GithubClient's lifetime instead of just this
  # one call.
  def actions_job_logs_response(repo_slug, job_id)
    path = "/repos/#{repo_slug}/actions/jobs/#{job_id}/logs"
    response = actions_job_logs_connection.get(path)
    return response unless response.status == 401 && installation_auth?

    @installation.invalidate_cached_token!
    @access_token = @installation.fresh_token
    @actions_job_logs_connection = nil
    actions_job_logs_connection.get(path)
  end

  def fetch_actions_job_log_blob(url)
    return nil if url.blank?

    response = Faraday.new(request: self.class.connection_options[:request]) { |conn| conn.adapter Faraday.default_adapter }.get(url)
    return nil unless response.success?

    response.body.to_s.presence&.safe_byteslice(0, ACTIONS_JOB_LOG_MAX_BYTES)
  rescue Faraday::Error => e
    Rails.logger.warn("[GithubClient] could not fetch Actions job log blob: #{e.message}")
    nil
  end

  def actions_job_logs_connection
    @actions_job_logs_connection ||= Faraday.new(url: @client.api_endpoint, request: self.class.connection_options[:request]) do |conn|
      conn.headers["Authorization"] = "token #{access_token}"
      conn.headers["Accept"] = "application/vnd.github+json"
      conn.headers["User-Agent"] = USER_AGENT
      conn.adapter Faraday.default_adapter
    end
  end

  # GitHub marks a job it never started (failed payments, a spending limit)
  # "failure" with no runner and no steps.
  def actions_job_not_started?(check_run:, job:)
    check_run.conclusion.to_s == "failure" && Array(job.steps).empty? && job.runner_name.to_s.empty?
  end

  def actions_infrastructure_failure?(check_run:, job:, failed_step_names:)
    return false unless check_run.conclusion.to_s == "failure"
    return false if failed_step_names.empty?

    (failed_step_names - ACTIONS_INFRA_SETUP_STEP_NAMES).empty?
  end

  # Wraps an Octokit call. On success, persists the rate-limit headers the
  # response carries (every GitHub API response includes them for free). On
  # TooManyRequests, persists the headers from the error response and writes
  # a JobLog against the current run if one is active on this thread.
  def track_rate_limits(response_client: -> { @client }, operation: nil, repo_slug: nil)
    operation ||= inferred_operation
    repo_slug ||= inferred_repo_slug
    result = yield
    response = response_client.call.last_response
    persist_rate_limit_headers!(response&.headers)
    record_api_usage!(headers: response&.headers, status: response&.status, rate_limited: false, operation: operation, repo_slug: repo_slug)
    mark_successful_pat_fallback!
    result
  rescue Octokit::Unauthorized
    raise unless installation_auth?

    result = retry_with_refreshed_installation_or_fallback!(repo_slug: repo_slug) { yield }
    response = response_client.call.last_response
    persist_rate_limit_headers!(response&.headers)
    record_api_usage!(headers: response&.headers, status: response&.status, rate_limited: false, operation: operation, repo_slug: repo_slug)
    mark_successful_pat_fallback!
    result
  rescue Octokit::NotFound => e
    raise unless installation_auth?

    result = recover_from_installation_not_found!(e, repo_slug: repo_slug) { yield }
    response = response_client.call.last_response
    persist_rate_limit_headers!(response&.headers)
    record_api_usage!(headers: response&.headers, status: response&.status, rate_limited: false, operation: operation, repo_slug: repo_slug)
    mark_successful_pat_fallback!
    result
  rescue Octokit::TooManyRequests => e
    persist_rate_limit_headers!(e.response_headers)
    record_api_usage!(headers: e.response_headers, status: github_error_status(e), rate_limited: true, operation: operation, repo_slug: repo_slug)
    mark_api_rate_limited!(e, e.response_headers)
    write_rate_limit_job_log!(e.response_headers)
    raise
  rescue Octokit::Forbidden => e
    persist_rate_limit_headers!(e.response_headers)
    record_api_usage!(headers: e.response_headers, status: github_error_status(e), rate_limited: github_rate_limit_error?(e), operation: operation, repo_slug: repo_slug)
    mark_api_rate_limited!(e, e.response_headers) if github_rate_limit_error?(e)
    raise
  rescue *FailureProblems::GithubApi::CONNECTION_ERRORS => e
    # The request never got a response, and the exception carries no URL.
    # This is the boundary that knows the call was to GitHub; say so on the
    # error itself so failure classification needn't read its message.
    e.extend(GithubConnectionFailure) unless e.is_a?(GithubConnectionFailure)
    raise
  end

  def inferred_operation
    caller_locations(2, 12)
      .map(&:base_label)
      .reject { |label| label.in?(%w[track_rate_limits recover_from_installation_not_found! retry_with_refreshed_installation_or_fallback!]) }
      .first
      .presence || "unknown"
  end

  def inferred_repo_slug
    @repository&.slug
  end

  def record_api_usage!(headers:, status:, rate_limited:, operation:, repo_slug:)
    return unless headers&.key?("x-ratelimit-resource")

    GithubApiUsageRollup.record!(
      auth_source: @auth_source,
      installation: @installation,
      user: @user,
      repository: @repository,
      repo_slug: repo_slug,
      operation: operation,
      headers: headers,
      status: status,
      rate_limited: rate_limited
    )
  end

  def github_error_status(error)
    return error.response_status if error.respond_to?(:response_status)

    error.response_headers&.[]("status")&.to_i
  end

  def recover_from_installation_not_found!(error, repo_slug:, refresh_attempted: false)
    raise error if repo_slug.blank? || installation_can_access_repository?(repo_slug)

    with_pat_fallback_after_installation_failure!(
      @installation,
      error,
      original_access_token: @access_token,
      refresh_attempted: refresh_attempted,
      refresh_succeeded: refresh_attempted
    ) { yield }
  end

  # GitHub deliberately returns 404 both for an absent resource and for a
  # repository outside an installation's selection. Probe repository metadata
  # once to tell those cases apart without retrying the failed resource call.
  def installation_can_access_repository?(repo_slug)
    @client.repository(repo_slug)
    true
  rescue Octokit::NotFound
    false
  end

  def retry_with_refreshed_installation_or_fallback!(repo_slug:)
    original_installation = @installation
    original_access_token = @access_token

    begin
      original_installation.invalidate_cached_token!
      refresh_installation_client!(original_installation)
    rescue Octokit::Error, ArgumentError => refresh_error
      return with_pat_fallback_after_installation_failure!(
        original_installation,
        refresh_error,
        original_access_token: original_access_token,
        refresh_attempted: true,
        refresh_succeeded: false
      ) { yield }
    end

    yield
  rescue Octokit::NotFound => retry_error
    recover_from_installation_not_found!(retry_error, repo_slug: repo_slug, refresh_attempted: true) { yield }
  rescue Octokit::Unauthorized => retry_error
    with_pat_fallback_after_installation_failure!(
      original_installation,
      retry_error,
      original_access_token: original_access_token,
      refresh_attempted: true,
      refresh_succeeded: true
    ) { yield }
  end

  def with_pat_fallback_after_installation_failure!(installation, error, original_access_token:, refresh_attempted:, refresh_succeeded:)
    fallback_to_pat_after_installation_failure!(
      installation,
      error,
      refresh_attempted: refresh_attempted,
      refresh_succeeded: refresh_succeeded
    )
    yield
  rescue Octokit::Unauthorized, Octokit::NotFound => fallback_error
    # A missing fallback credential re-raises the original installation
    # error before changing clients; it was already recorded above.
    raise if installation_auth?

    restore_installation_client!(installation, original_access_token)
    GithubAuthFallbackRecorder.record!(
      repository: @repository,
      installation: installation,
      operation_type: "api",
      error: fallback_error,
      refresh_attempted: refresh_attempted,
      refresh_succeeded: refresh_succeeded
    )
    raise
  end

  def restore_installation_client!(installation, access_token)
    @installation = installation
    @auth_source = :installation
    @access_token = access_token
    @pat_fallback_from_installation = nil
    @client = build_octokit_client
    @uncached_client = nil
    @actions_job_logs_connection = nil
  end

  def refresh_installation_client!(installation)
    @installation = installation
    @auth_source = :installation
    @access_token = installation.fresh_token
    @client = build_octokit_client
    @uncached_client = nil
    @actions_job_logs_connection = nil
  end

  def fallback_to_pat_after_installation_failure!(installation, error, refresh_attempted:, refresh_succeeded:)
    GithubAuthFallbackRecorder.record!(
      repository: @repository,
      installation: installation,
      operation_type: "api",
      error: error,
      refresh_attempted: refresh_attempted,
      refresh_succeeded: refresh_succeeded
    )
    fallback_user = @user || @repository&.user
    raise error if fallback_user.blank? || fallback_user.github_token.blank?

    @auth_source = :pat
    @installation = nil
    @user = fallback_user
    @access_token = fallback_user.github_token
    @pat_fallback_from_installation = installation
    @client = build_octokit_client
    @uncached_client = nil
    @actions_job_logs_connection = nil
  end

  def note_installation_fallback!(installation)
    @pat_fallback_from_installation = installation
  end
  public :note_installation_fallback!

  def mark_successful_pat_fallback!
    return unless @pat_fallback_from_installation && @auth_source == :pat

    GithubAuthFallbackRecorder.mark_effective_pat!
    @pat_fallback_from_installation = nil
  end

  def cache_namespace
    installation_auth? ? "i#{@installation.id}" : "u#{@user.id}"
  end

  RATE_LIMIT_PERSIST_COALESCE = 10.minutes

  def persist_rate_limit_headers!(headers)
    subject = rate_limit_subject
    return unless headers && subject
    remaining = headers["x-ratelimit-remaining"]
    return unless remaining

    remaining_i = remaining.to_i
    # Each GitHub API call triggers this writer through the Faraday
    # middleware, so multiple concurrent pollers race on the user row.
    # That contention used to bleed into the credentials-update path
    # in the request thread: the operator's UPDATE waited behind a
    # train of background writers and hit `innodb_lock_wait_timeout`.
    limit_i = headers["x-ratelimit-limit"].to_i
    reset_at = Time.at(headers["x-ratelimit-reset"].to_i)
    resource = headers["x-ratelimit-resource"]

    # Skip healthy snapshots while the local row is fresh. The exact
    # remaining counter can move on every uncached GitHub request, and
    # persisting each decrement turns background pollers into a write
    # convoy on users.id. Still write immediately when the bucket changes
    # or the remaining count reaches zero, because those affect admission
    # and operator diagnostics.
    if fresh_matching_rate_limit_snapshot?(remaining_i: remaining_i, limit_i: limit_i, reset_at: reset_at, resource: resource)
      return
    end

    attributes = {
      gh_rate_limit_remaining:  remaining_i,
      gh_rate_limit_limit:      limit_i,
      gh_rate_limit_reset_at:   reset_at,
      gh_rate_limit_resource:   resource,
      gh_rate_limit_observed_at: Time.current
    }
    subject.assign_attributes(attributes)
    label = rate_limit_subject_label
    # Written after the outermost transaction commits, like AppEvents: issued
    # inline, the UPDATE joined the caller's transaction and held the user's
    # row -- the row every broadcast's sequence counter also updates -- until
    # that transaction committed, so one slow transaction that called GitHub
    # made unrelated broadcasts and runs time out on lock waits.
    after_outer_commit do
      rate_limit_persist_scope(
        subject,
        remaining_i: remaining_i,
        limit_i: limit_i,
        reset_at: reset_at,
        resource: resource
      ).update_all(attributes) # rubocop:disable Rails/SkipsModelValidations
      subject.mark_gh_api_blocked!("GitHub API rate limit exceeded for #{label}; resets #{reset_at.utc.iso8601}") if remaining_i.zero?
    end
  rescue => e
    Rails.logger.warn("[GithubClient] rate_limit persist failed: #{e.message}")
  end

  def after_outer_commit(&block)
    ActiveRecord.after_all_transactions_commit do
      block.call
    rescue => e
      Rails.logger.warn("[GithubClient] rate_limit persist failed: #{e.message}")
    end
  end

  def rate_limit_persist_scope(subject, remaining_i:, limit_i:, reset_at:, resource:)
    scope = subject.class.where(id: subject.id)
    return scope if remaining_i.zero?

    scope.where(
      [
        "gh_rate_limit_observed_at IS NULL",
        "gh_rate_limit_observed_at <= :fresh_before",
        "gh_rate_limit_limit IS NULL",
        "gh_rate_limit_limit <> :limit",
        "gh_rate_limit_resource IS NULL",
        "gh_rate_limit_resource <> :resource",
        "gh_rate_limit_reset_at IS NULL",
        "gh_rate_limit_reset_at <> :reset_at",
        "gh_rate_limit_remaining IS NULL",
        "gh_rate_limit_remaining <= 0"
      ].join(" OR "),
      fresh_before: RATE_LIMIT_PERSIST_COALESCE.ago,
      limit: limit_i,
      resource: resource,
      reset_at: reset_at
    )
  end

  def fresh_matching_rate_limit_snapshot?(remaining_i:, limit_i:, reset_at:, resource:)
    subject = rate_limit_subject
    return false unless subject
    return false unless subject.gh_rate_limit_observed_at&.> RATE_LIMIT_PERSIST_COALESCE.ago
    return false unless subject.gh_rate_limit_limit.to_i == limit_i
    return false unless subject.gh_rate_limit_resource.to_s == resource.to_s
    return false unless same_second?(subject.gh_rate_limit_reset_at, reset_at)
    return false if remaining_i.zero?

    subject.gh_rate_limit_remaining.to_i.positive?
  end

  def rate_limit_subject
    installation_auth? ? @installation : @user
  end

  def rate_limit_subject_label
    installation_auth? ? "installation" : "user"
  end

  def github_rate_limit_error?(error)
    headers = error.response_headers
    remaining = headers&.[]("x-ratelimit-remaining")
    error.is_a?(Octokit::TooManyRequests) || error.is_a?(Octokit::AbuseDetected) ||
      headers&.[]("retry-after").present? ||
      (remaining.present? && remaining.to_i.zero?)
  end

  def triage_pull_request_page(repo_slug, state:, limit:, page: 1)
    track_rate_limits do
      @client.get("repos/#{repo_slug}/pulls", state: state, per_page: limit, page: page)
    end
  end

  def merged_pull_requests_for_triage(repo_slug, limit:)
    merged = []
    page = 1

    while merged.length < limit
      pulls = triage_pull_request_page(repo_slug, state: "closed", limit: limit, page: page)
      merged.concat(pulls.select { |pull| pull.merged_at.present? })
      break if pulls.length < limit

      page += 1
    end

    merged.first(limit)
  end

  def mark_api_rate_limited!(error, headers)
    subject = rate_limit_subject
    return unless subject

    reset_at = rate_limit_reset_at(headers) || 15.minutes.from_now
    attributes = {
      gh_rate_limit_remaining: 0,
      gh_rate_limit_limit: headers&.[]("x-ratelimit-limit")&.to_i,
      gh_rate_limit_reset_at: reset_at,
      gh_rate_limit_resource: headers&.[]("x-ratelimit-resource").presence || "core",
      gh_rate_limit_observed_at: Time.current
    }.compact
    subject.assign_attributes(attributes)
    message = error.message
    after_outer_commit do
      subject.class.where(id: subject.id).update_all(attributes) # rubocop:disable Rails/SkipsModelValidations
      subject.mark_gh_api_blocked!(message)
    end
  rescue => e
    Rails.logger.warn("[GithubClient] rate_limit block persist failed: #{e.message}")
  end

  def rate_limit_reset_at(headers)
    reset_epoch = headers&.[]("x-ratelimit-reset").to_i
    Time.at(reset_epoch) if reset_epoch.positive?
  end

  def same_second?(left, right)
    left.present? && right.present? && left.to_i == right.to_i
  end

  def write_rate_limit_job_log!(headers)
    run = Thread.current[:syrus_current_run]
    return unless run
    resource   = headers&.[]("x-ratelimit-resource") || "core"
    reset_epoch = headers&.[]("x-ratelimit-reset").to_i
    reset_str  = reset_epoch > 0 ? Time.at(reset_epoch).utc.strftime("%H:%M UTC") : "unknown"
    chunk      = "[rate-limited] #{resource} quota exhausted; resets #{reset_str}"
    JobLog.append!(run: run, chunk: chunk, kind: "rate_limited")
  rescue => e
    Rails.logger.warn("[GithubClient] rate_limit log write failed: #{e.message}")
  end

  def ensure_bug_report_branch!(repo_slug, branch)
    @client.ref(repo_slug, "heads/#{branch}")
  rescue Octokit::NotFound
    repo_info = @client.repository(repo_slug)
    tip_sha = @client.ref(repo_slug, "heads/#{repo_info.default_branch}").object.sha
    @client.create_ref(repo_slug, "refs/heads/#{branch}", tip_sha)
  end

  def tag_matches_pattern?(tag_name, pattern)
    pattern = pattern.to_s
    if pattern.match?(/[*?\[]/)
      File.fnmatch?(pattern, tag_name, File::FNM_PATHNAME)
    else
      tag_name.start_with?(pattern)
    end
  end
end
