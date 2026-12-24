class PullRequestOpener
  # The head has no commits ahead of base, so GitHub would refuse the PR.
  # Raised only for callers that opt in with `require_commits: true`, decided
  # from the compare API's ahead_by rather than from GitHub's refusal text.
  class NoCommitsBetween < StandardError; end

  # repository     — where the PR is opened (target / upstream for cross-fork)
  # head_repository — where the branch lives (fork repo); defaults to repository
  def initialize(repository, client: nil, head_repository: nil)
    @repository = repository
    @head_repository = head_repository || repository
    @client = client || GithubClient.for(repository: @repository, user: @repository.user)
  end

  # Returns the new or already-open PR number.
  def open(branch:, title:, body:, job: nil, base: nil, require_commits: false)
    base_branch = base.presence || job&.effective_base_branch || @repository.default_branch
    head = head_ref(branch)

    if (existing = existing_open_pull_request(base: base_branch, head: head))
      return existing.number
    end

    ensure_commits_ahead!(base: base_branch, head: head) if require_commits

    pr = @client.create_pull_request(
      @repository.slug,
      base: base_branch,
      head: head,
      title: title,
      body: body
    )
    pr.number
  rescue Octokit::Error => e
    if unprocessable?(e) && (existing = existing_open_pull_request(base: base_branch, head: head))
      return existing.number
    end

    if transient_github_error?(e) && (existing = existing_open_pull_request(base: base_branch, head: head))
      return existing.number
    end

    raise
  end

  private

  def ensure_commits_ahead!(base:, head:)
    return if @client.head_ahead_of_base?(@repository.slug, base, head)

    raise NoCommitsBetween, "#{head} has no commits ahead of #{base}"
  rescue Octokit::NotFound
    # Unknown head or base: let creation report it.
    nil
  end

  def head_ref(branch)
    "#{@head_repository.owner}:#{branch}"
  end

  def existing_open_pull_request(base:, head:)
    # This lookup is the idempotency barrier around PR creation. A cached empty
    # response can survive an ambiguous 5xx where GitHub created the PR, making
    # both the immediate recovery and a later retry miss the existing PR.
    @client.open_pull_request_for_head(@repository.slug, base: base, head: head, bypass_cache: true)
  end

  # A 422 may mean the PR already exists (GitHub words that as prose), so on
  # any 422 the head lookup in #existing_open_pull_request decides: a PR found
  # there is recovered, otherwise the 422 is re-raised.
  def unprocessable?(error)
    error.respond_to?(:response_status) && error.response_status.to_i == 422
  end

  def transient_github_error?(error)
    error.respond_to?(:response_status) && error.response_status.to_i >= 500
  end
end
