class Installation < ApplicationRecord
  TOKEN_REFRESH_WINDOW = 5.minutes
  ACCESS_TOKENS_PATH = "/app/installations/%<id>s/access_tokens".freeze

  encrypts :cached_token

  belongs_to :user
  has_many :repositories, dependent: :nullify
  has_many :repository_memberships, dependent: :nullify

  validates :github_installation_id, presence: true, uniqueness: true
  validates :account_login, presence: true
  validates :account_id, presence: true
  validates :account_type, presence: true, inclusion: { in: %w[User Organization] }
  validates :installed_at, presence: true
  validates :repository_selection, presence: true, inclusion: { in: %w[all selected] }

  scope :active, -> { where(removed_at: nil) }

  def active?
    removed_at.blank?
  end

  def renew_push_token!
    refresh_token!
    true
  end

  def fresh_token
    return cached_token if cached_token.present? && cached_token_expires_at.present? && cached_token_expires_at > TOKEN_REFRESH_WINDOW.from_now

    refresh_token!
  end

  # Minted for a single agent invocation. Unlike +fresh_token+, this token is
  # never cached or persisted and GitHub limits it to one repository and the
  # explicitly requested permission set.
  def scoped_token(repository:, permissions:)
    raise ArgumentError, "installation does not cover repository" unless covers_repository?(repository)

    settings = AppSetting.current
    raise ArgumentError, "GitHub App is not configured" if settings.github_app_id.blank? || settings.github_app_private_key_pem.blank?

    response = Faraday.post(
      "#{GithubAppClient::API_ROOT}#{format(ACCESS_TOKENS_PATH, id: github_installation_id)}"
    ) do |req|
      req.headers["Accept"] = "application/vnd.github+json"
      req.headers["Authorization"] = "Bearer #{GithubAppClient.app_jwt(settings)}"
      req.headers["User-Agent"] = GithubClient::USER_AGENT
      req.headers["X-GitHub-Api-Version"] = "2022-11-28"
      req.headers["Content-Type"] = "application/json"
      req.body = JSON.generate(
        repository_ids: [ repository.github_repository_id ],
        permissions: permissions
      )
    end
    raise github_error(response) unless response.success?

    payload = JSON.parse(response.body)
    { token: payload.fetch("token"), expires_at: Time.iso8601(payload.fetch("expires_at")) }
  end

  def invalidate_cached_token!
    update!(cached_token: nil, cached_token_expires_at: nil)
  end

  def mark_gh_api_blocked!(reason)
    reason = reason.to_s[0, 500]
    return if gh_api_blocked_at && gh_api_blocked_reason == reason

    blocked_at = Time.current
    update_columns(gh_api_blocked_at: blocked_at, gh_api_blocked_reason: reason)
    assign_attributes(gh_api_blocked_at: blocked_at, gh_api_blocked_reason: reason)
  end

  def clear_gh_api_blocked!
    return unless gh_api_blocked_at

    update_columns(gh_api_blocked_at: nil, gh_api_blocked_reason: nil)
    assign_attributes(gh_api_blocked_at: nil, gh_api_blocked_reason: nil)
  end

  def gh_api_blocked?
    gh_api_blocked_at.present?
  end

  def github_api_rate_limited?(now: Time.current)
    gh_rate_limit_remaining.to_i <= 0 && gh_rate_limit_reset_at.present? && gh_rate_limit_reset_at > now
  end

  def covers_repository?(repository)
    return false unless account_login.casecmp?(repository.owner.to_s)
    return true if repository_selection == "all"

    repository.github_repository_id.present? && Array(selected_repository_ids).map(&:to_i).include?(repository.github_repository_id.to_i)
  end

  private

  def refresh_token!
    settings = AppSetting.current
    raise GithubCredentialsUnavailable, "GitHub App is not configured" if settings.github_app_id.blank? || settings.github_app_private_key_pem.blank?

    response = Faraday.post(
      "#{GithubAppClient::API_ROOT}#{format(ACCESS_TOKENS_PATH, id: github_installation_id)}"
    ) do |req|
      req.headers["Accept"] = "application/vnd.github+json"
      req.headers["Authorization"] = "Bearer #{GithubAppClient.app_jwt(settings)}"
      req.headers["User-Agent"] = GithubClient::USER_AGENT
      req.headers["X-GitHub-Api-Version"] = "2022-11-28"
    end
    raise github_error(response) unless response.success?

    payload = JSON.parse(response.body)
    update!(
      cached_token: payload.fetch("token"),
      cached_token_expires_at: Time.iso8601(payload.fetch("expires_at"))
    )
    cached_token
  end

  def github_error(response)
    case response.status
    when 401 then Octokit::Unauthorized.new(response)
    when 404 then Octokit::NotFound.new(response)
    else Octokit::Error.new(response)
    end
  end
end
