class BotIdentity
  RELAYED_COMMENT_MARKER = "<!-- syrus-relayed-comment -->".freeze
  DEFAULT_NAME = "Syrus".freeze
  DEFAULT_EMAIL = "syrus@noreply.invalid".freeze

  def self.for(job)
    new(job)
  end

  # Builds an identity for a writable checkout not yet tied to a Job -- a
  # Coding Mode chat checkout, which commits locally before any handoff
  # creates the Job that would otherwise drive #for. Mirrors the ordinary-Job
  # precedence in Job#bot_authored_pull_request? (the owner's own connected
  # PAT wins; otherwise fall back to the repository's active GitHub App bot)
  # without the infrastructure/system_kind branch, which only applies to
  # internal Jobs that never originate from a chat checkout.
  def self.for_owner(user, repository:)
    new(RepositoryOwnerSubject.new(user: user, repository: repository))
  end

  def self.prefix_comment(body, on_behalf_of: nil)
    return body if on_behalf_of.blank?

    handle = github_handle(on_behalf_of)
    return body if handle.blank?

    "#{RELAYED_COMMENT_MARKER}\nSyrus on behalf of @#{handle}\n\n#{body}"
  end

  def self.github_handle(user)
    user.github_handle.presence || fallback_handle(user)
  end

  def self.human_name(user)
    user.name.presence || user.github_handle.presence || user.email_address.to_s.split("@", 2).first.presence || "Syrus operator"
  end

  def self.fallback_handle(user)
    user.email_address.to_s.split("@", 2).first
      .downcase
      .gsub(/[^a-z0-9-]+/, "-")
      .gsub(/\A-+|-+\z/, "")
      .presence
  end
  private_class_method :fallback_handle

  def initialize(job)
    @job = job
    @user = job.user
  end

  def git_name
    if app_author?
      "#{app_slug}[bot]"
    else
      self.class.human_name(@user)
    end
  end

  def git_email
    if app_author?
      "#{app_slug}[bot]@users.noreply.github.com"
    else
      @user.email_address
    end
  end

  # The GitHub login expected on comments written with this Job's captured
  # credential. This intentionally follows credential_mode rather than the
  # currently available credential so comment ownership remains stable when
  # an installation or PAT changes after the Job was created.
  def github_login
    if @job.credential_mode == "app"
      "#{app_slug.delete_suffix("[bot]")}[bot]" if app_slug.present?
    else
      @user&.github_handle.to_s.presence
    end
  end

  def authored_github_comment?(comment)
    expected_login = github_login
    expected_login.present? && comment.user&.login.to_s.casecmp?(expected_login)
  end

  def co_authored_by_trailer
    return nil unless app_author?
    return nil if @job.cron?
    return nil if @user.blank? || @user.email_address.blank?

    "Co-Authored-By: #{self.class.human_name(@user)} <#{@user.email_address}>"
  end

  def append_co_authored_by(message)
    trailer = co_authored_by_trailer
    return message if trailer.blank? || message.to_s.include?(trailer)

    [ message.to_s.rstrip, "", trailer ].join("\n")
  end

  private

  def app_author?
    app_slug.present? && @job.bot_authored_pull_request?
  end

  def app_slug
    AppSetting.current.github_app_slug.to_s.presence
  end

  # Presents the same #user / #bot_authored_pull_request? / #cron? surface
  # BotIdentity needs from a Job, for a checkout that has no Job yet.
  class RepositoryOwnerSubject
    attr_reader :user

    def initialize(user:, repository:)
      @user = user
      @repository = repository
    end

    def bot_authored_pull_request?
      return false unless @repository&.app_credential_active?

      @user.blank? || @user.github_token.blank?
    end

    def cron?
      false
    end
  end
  private_constant :RepositoryOwnerSubject
end
