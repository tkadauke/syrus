class RepositoryInfo
  Result = Data.define(:recent_commits, :branches, :remote_default_branch, :canonical_slug, :provenance, :incomplete_fields)

  def self.call(repository:, chat_session:, client: nil)
    new(repository:, chat_session:, client:).call
  end

  def initialize(repository:, chat_session:, client: nil, git: GitRunner.new)
    @repository = repository
    @chat_session = chat_session
    @client = client
    @git = git
  end

  def call
    client = @client || GithubClient.for(repository: @repository, user: @chat_session.user)
    identity = fetch_identity(client)
    remote_slug = identity&.fetch(:canonical_slug) || @repository.slug
    commits = fetch_field(:recent_commits) { client.repository_commits(remote_slug, default_branch: @repository.default_branch) }
    branches = fetch_field(:branches) { client.repository_branches(remote_slug) }

    Result.new(
      recent_commits: commits,
      branches: branches,
      remote_default_branch: identity&.fetch(:default_branch),
      canonical_slug: identity&.fetch(:canonical_slug),
      provenance: @provenance,
      incomplete_fields: @incomplete_fields
    )
  rescue ArgumentError
    initialize_results
    record_incomplete(:recent_commits, :github_credentials_missing, "Connect GitHub credentials or an installation for this attached repository.")
    record_incomplete(:branches, :github_credentials_missing, "Connect GitHub credentials or an installation for this attached repository.")
    local_result
  end

  private

  def fetch_identity(client)
    initialize_results
    identity = client.repository_info(@repository.slug)
    @provenance[:remote_repository] = "github"
    record_default_branch_mismatch(identity)
    if identity.fetch(:canonical_slug).casecmp?(@repository.slug)
      identity
    else
      record_incomplete(:remote_repository, :repository_renamed_or_transferred,
                        "GitHub reports this attached repository as #{identity.fetch(:canonical_slug)}; update the repository attachment.")
      identity
    end
  rescue Octokit::NotFound => original_error
    begin
      identity = fetch_identity_by_id(client)
      return identity if identity

      record_remote_error(original_error)
    rescue Octokit::NotFound
      record_remote_error(original_error)
    rescue Octokit::Error => fallback_error
      record_remote_error(fallback_error)
    end
    nil
  rescue Octokit::Error => e
    record_remote_error(e)
    nil
  end

  def fetch_identity_by_id(client)
    return if @repository.github_repository_id.blank?

    identity = client.repository_info(@repository.github_repository_id)
    @provenance[:remote_repository] = "github_repository_id"
    record_default_branch_mismatch(identity)
    record_incomplete(:remote_repository, :repository_renamed_or_transferred,
                      "GitHub reports this attached repository as #{identity.fetch(:canonical_slug)}; update the repository attachment.")
    identity
  end

  def fetch_field(field)
    value = yield
    @provenance[field] = "github"
    value
  rescue Octokit::Error => e
    record_incomplete(field, *classification(e))
    local_value(field)
  end

  def record_default_branch_mismatch(identity)
    remote = identity.fetch(:default_branch).to_s
    return if remote == @repository.default_branch

    record_incomplete(
      :default_branch,
      :default_branch_mismatch,
      "The attached default branch is #{@repository.default_branch}, but GitHub reports #{remote}; update the repository configuration."
    )
  end

  def record_remote_error(error)
    code, message = classification(error)
    record_incomplete(:remote_repository, code, message)
  end

  def classification(error)
    raise error
  rescue Octokit::TooManyRequests
    [ :rate_limited, "GitHub rate limiting prevented a current repository snapshot; retry after the limit resets." ]
  rescue Octokit::Forbidden => forbidden
    if rate_limit_exhausted?(forbidden)
      [ :rate_limited, "GitHub rate limiting prevented a current repository snapshot; retry after the limit resets." ]
    else
      [ :permission_denied, "GitHub denied access to this attached repository; check the credential's repository permissions." ]
    end
  rescue Octokit::Unauthorized
    [ :permission_denied, "GitHub denied access to this attached repository; check the credential's repository permissions." ]
  rescue Octokit::Conflict
    [ :empty_repository, "The attached GitHub repository has no commits yet." ]
  rescue Octokit::NotFound
    code = not_found_code
    [ code, not_found_message(code) ]
  rescue Octokit::ServerError
    [ :github_transient_failure, "GitHub is temporarily unavailable; retry this read-only request." ]
  rescue Octokit::Error
    [ :github_failure, "GitHub could not provide current repository metadata; verify the repository configuration and retry." ]
  end

  def rate_limit_exhausted?(error)
    error.response_headers.to_h["x-ratelimit-remaining"].to_s == "0"
  rescue NoMethodError
    false
  end

  def not_found_code
    installation = GithubClient.active_installation_for(repository: @repository, user: @chat_session.user)
    return :installation_missing if installation && !installation.covers_repository?(@repository)
    return :permission_denied if checkout_available?

    :repository_missing
  end

  def not_found_message(code)
    case code
    when :installation_missing
      "The GitHub App installation does not include this attached repository; grant the installation access and retry."
    when :permission_denied
      "The attached repository is locally available, but GitHub credentials cannot read it; grant repository access and retry."
    else
      "GitHub could not find this attached repository; verify that it still exists and has not been renamed or transferred."
    end
  end

  def initialize_results
    @provenance ||= {
      repository: "attached_repository",
      default_branch: "attached_repository"
    }
    @incomplete_fields ||= []
  end

  def record_incomplete(field, code, message)
    return if @incomplete_fields.any? { |entry| entry[:field] == field.to_s && entry[:code] == code.to_s }

    @incomplete_fields << { field: field.to_s, code: code.to_s, message: message }
  end

  def local_result
    Result.new(
      recent_commits: local_value(:recent_commits),
      branches: local_value(:branches),
      remote_default_branch: nil,
      canonical_slug: nil,
      provenance: @provenance,
      incomplete_fields: @incomplete_fields
    )
  end

  def local_value(field)
    unless checkout_available?
      @provenance[field] = "unavailable"
      return []
    end

    value = field == :recent_commits ? local_commits : local_branches
    @provenance[field] = "local_checkout"
    value
  rescue GitRunner::GitError
    @provenance[field] = "unavailable"
    []
  end

  def checkout_available?
    checkout_path.join(".git").directory?
  end

  def checkout_path
    @checkout_path ||= ChatWorkspace.repo_path_for(@chat_session, @repository)
  end

  def local_commits
    ref = "refs/remotes/origin/#{@repository.default_branch}"
    output = @git.run("log", "-10", "--format=%H%x09%s", ref, chdir: checkout_path.to_s)
    output.lines.filter_map do |line|
      sha, subject = line.chomp.split("\t", 2)
      { sha: sha, subject: subject } if sha.present?
    end
  end

  def local_branches
    output = @git.run("for-each-ref", "--format=%(refname:strip=3)%09%(objectname)", "refs/remotes/origin", chdir: checkout_path.to_s)
    output.lines.filter_map do |line|
      name, sha = line.chomp.split("\t", 2)
      { name: name, sha: sha } if name.present? && name != "HEAD"
    end
  end
end
