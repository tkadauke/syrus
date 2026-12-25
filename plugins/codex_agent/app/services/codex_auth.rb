require "fileutils"
require "json"

class CodexAuth
  class Error < Syrus::Host::AgentProviderConfigurationError; end

  DEFAULT_REFRESH_LOCK_TIMEOUT_SECONDS = 30.minutes.to_i
  # MySQL rejects user-level lock names longer than 64 characters. Spelled
  # out, a provider account's UUID pushed the name to 70, and every Codex run
  # that had to refresh a ChatGPT login failed before invoking the agent. A
  # digest keeps the lock per user and account at a fixed length.
  REFRESH_LOCK_PREFIX = "syrus:codex_auth:".freeze
  MYSQL_LOCK_NAME_LIMIT = 64

  Result = Data.define(:api_key)

  class << self
    def with_refresh_lock(user:, provider_account: nil, timeout: DEFAULT_REFRESH_LOCK_TIMEOUT_SECONDS)
      return yield unless refreshing_login?(user, provider_account)

      if mysql?
        with_mysql_refresh_lock(user, provider_account, timeout: timeout) { yield }
      else
        with_local_refresh_lock(user, provider_account) { yield }
      end
    end

    def refresh_lock_name(user, provider_account)
      identity = "#{user.id}:#{provider_account&.public_id || 'legacy'}"
      "#{REFRESH_LOCK_PREFIX}#{Digest::SHA256.hexdigest(identity).first(40)}"
    end

    private

    def refreshing_login?(user, provider_account)
      mode = provider_account&.credential(:codex_auth_mode) || user.codex_auth_mode
      Modes::REGISTRY.fetch(mode.to_s, nil)&.refreshes_login? || false
    end

    def mysql?
      ActiveRecord::Base.connection.adapter_name.match?(/mysql/i)
    end

    def with_mysql_refresh_lock(user, provider_account, timeout:)
      lock_name = refresh_lock_name(user, provider_account)

      ActiveRecord::Base.connection_pool.with_connection do |connection|
        quoted_name = connection.quote(lock_name)
        result = connection.select_value("SELECT GET_LOCK(#{quoted_name}, #{Integer(timeout)})")
        unless result.to_i == 1
          raise Error.new("Timed out waiting for another Codex ChatGPT login refresh to finish",
                          problem_code: :codex_login_refresh_busy,
                          evidence: { lock_wait_seconds: Integer(timeout) })
        end

        begin
          user.reload
          yield
        ensure
          connection.select_value("SELECT RELEASE_LOCK(#{quoted_name})")
        end
      end
    end

    def with_local_refresh_lock(user, provider_account)
      local_refresh_mutex_for([ user.id, provider_account&.public_id ]).synchronize do
        user.reload
        provider_account&.reload
        yield
      end
    end

    def local_refresh_mutex_for(user_id)
      @local_refresh_mutex_guard ||= Mutex.new
      @local_refresh_mutexes ||= {}
      @local_refresh_mutex_guard.synchronize do
        @local_refresh_mutexes[user_id] ||= Mutex.new
      end
    end
  end

  def initialize(user:, codex_home:, provider_account: nil, runner: nil)
    @user = user
    @provider_account = provider_account
    @codex_home = codex_home.to_s
    @runner = runner || method(:default_runner)
  end

  def prepare!
    Modes.for(credential(:codex_auth_mode)).prepare(self)
  end

  def persist_updated_auth_json
    return unless Modes.for(credential(:codex_auth_mode)).refreshes_login?
    return unless File.exist?(auth_path)

    auth_json = normalized_auth_json(File.read(auth_path))
    lock_options = { user: @user }
    lock_options[:provider_account] = @provider_account if @provider_account
    self.class.with_refresh_lock(**lock_options) do
      if stale_prepared_auth?
        Rails.logger.info(
          "Skipped persisting refreshed Codex auth.json for user #{@user.id}: stored credential changed during invocation"
        )
        return
      end

      if @provider_account
        payload = @provider_account.credential_payload.to_h.merge("codex_auth_json" => auth_json)
        @provider_account.update!(credential_payload: payload) if credential(:codex_auth_json) != auth_json
        @user.update!(codex_auth_json: auth_json) if @provider_account.default? && @user.codex_auth_json != auth_json
      elsif @user.codex_auth_json != auth_json
        @user.update!(codex_auth_json: auth_json)
      end
    end
  rescue StandardError => e
    Rails.logger.warn(
      "Failed to persist refreshed Codex auth.json for user #{@user.id}: #{e.message}"
    )
  end

  private

  def prepare_api_key
    raise Error, "Codex API key is not configured" if credential(:codex_api_key).blank?

    Result.new(api_key: credential(:codex_api_key))
  end

  def prepare_chatgpt_login
    raise Error, "Codex auth.json is not configured" if credential(:codex_auth_json).blank?

    auth_json = normalized_auth_json(credential(:codex_auth_json))
    @prepared_auth_json = auth_json
    FileUtils.mkdir_p(@codex_home)
    @runner.call(
      codex_home: @codex_home,
      auth_json: auth_json
    )
    Result.new(api_key: nil)
  end

  def default_runner(codex_home:, auth_json:)
    FileUtils.mkdir_p(codex_home)
    auth_path = File.join(codex_home, "auth.json")
    return if File.exist?(auth_path) && File.read(auth_path) == auth_json

    File.write(auth_path, auth_json)
    File.chmod(0o600, auth_path)
  end

  def normalized_auth_json(raw_json)
    parsed = JSON.parse(raw_json)
    unless parsed.is_a?(Hash)
      raise Error, "Codex auth.json must be a JSON object with ChatGPT tokens"
    end

    tokens = parsed["tokens"]
    unless tokens.is_a?(Hash)
      raise Error, "Codex auth.json must be a JSON object with ChatGPT tokens"
    end

    %w[ id_token access_token refresh_token ].each do |key|
      raise Error, "Codex auth.json is missing tokens.#{key}" if tokens[key].blank?
    end

    JSON.pretty_generate(parsed) + "\n"
  rescue JSON::ParserError => e
    raise Error, "Codex auth.json is not valid JSON: #{e.message}"
  end

  def auth_path
    File.join(@codex_home, "auth.json")
  end

  def credential(name)
    @provider_account ? @provider_account.credential(name) : @user.public_send(name)
  end

  def stale_prepared_auth?
    @prepared_auth_json.present? &&
      credential(:codex_auth_json).present? &&
      normalized_auth_json(credential(:codex_auth_json)) != @prepared_auth_json
  end
end
