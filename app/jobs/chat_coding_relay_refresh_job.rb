class ChatCodingRelayRefreshJob < ApplicationJob
  queue_as :chat
  discard_on ActiveRecord::RecordNotFound

  # Distinct coding_checkout_prepare_status value stamped when this job is
  # correctly routed to the worker that recorded the checkout
  # (ChatSession#workspace_storage_key) but the checkout is no longer on that
  # worker's disk — a genuine loss (wiped disk, evicted PVC), not a routing
  # mistake. Never re-clone here: the checkout may hold uncommitted agent
  # work, and a silent re-clone would destroy it.
  WORKSPACE_LOST_STATUS = "workspace_lost".freeze

  # How long a queued or running refresh counts as in progress. A refresh that
  # never reaches the queue, or a worker killed mid-refresh, records no outcome;
  # without a bound its status read as in progress forever and every later
  # request returned early (F180).
  STATUS_LEASE = 10.minutes

  def self.in_progress?(chat_session, now: Time.current)
    return false unless %w[queued running].include?(chat_session.coding_relay_refresh_status)

    started = chat_session.coding_relay_refresh_started_at
    started.present? && started > now - STATUS_LEASE
  end

  def self.refresh_lock_key(chat_session_id)
    "chat-coding-relay-refresh/#{chat_session_id}"
  end

  def perform(chat_session_id)
    chat_session = ChatSession.find(chat_session_id)
    return if chat_session.deleted?

    repository = chat_session.repository
    return unless repository

    attempt = chat_session.coding_relay_refresh_attempt.to_i + 1
    chat_session.update_columns(
      coding_relay_refresh_status: "running",
      coding_relay_refresh_attempt: attempt,
      coding_relay_refresh_started_at: Time.current,
      coding_relay_refresh_finished_at: nil,
      coding_relay_refresh_failure: nil,
      updated_at: Time.current
    )

    path = ChatWorkspace.repo_path_for(chat_session, repository)
    if path.join(".git").directory?
      return if chat_session.reload.deleted?

      ChatWorkspace.refresh_relay_credentials!(chat_session, repository)
      verify_relay_ready!(chat_session.reload)
      chat_session.update_columns(
        coding_relay_refresh_status: "succeeded",
        coding_relay_refresh_finished_at: Time.current,
        coding_relay_refresh_failure: nil,
        updated_at: Time.current
      )
      return
    end

    record_missing_checkout!(chat_session, path)
  rescue StandardError => e
    record_refresh_failure!(chat_session, e) if chat_session&.persisted?
  ensure
    Rails.cache.delete(self.class.refresh_lock_key(chat_session_id))
  end

  private

  def verify_relay_ready!(chat_session)
    address = chat_session.coding_relay_address
    token = chat_session.coding_relay_token
    raise "relay did not publish credentials" if address.blank? || token.blank?

    uri = URI("http://#{address}/workspace/files?#{ { session_id: chat_session.id }.to_query }")
    http = Net::HTTP.new(uri.host, uri.port)
    http.open_timeout = 1
    http.read_timeout = 3
    request = Net::HTTP::Get.new(uri)
    request["Authorization"] = "Bearer #{token}"
    response = http.request(request)
    raise "relay readiness read-back returned HTTP #{response.code}" unless response.code.to_i == 200
  end

  def record_refresh_failure!(chat_session, error)
    message = "#{error.class}: #{error.message}".truncate(2_000)
    Rails.logger.error(
      "[ChatCodingRelayRefreshJob] refresh failed chat=#{chat_session.id} " \
      "repository=#{chat_session.repository_id} attempt=#{chat_session.coding_relay_refresh_attempt} " \
      "duration_ms=#{elapsed_ms(chat_session)} outcome=failed error=#{message}"
    )
    chat_session.update_columns(
      coding_relay_refresh_status: "failed",
      coding_relay_refresh_finished_at: Time.current,
      coding_relay_refresh_failure: message,
      updated_at: Time.current
    )
  end

  def elapsed_ms(chat_session)
    return 0 unless chat_session.coding_relay_refresh_started_at

    ((Time.current - chat_session.coding_relay_refresh_started_at) * 1_000).round
  end

  # Only treat this as a definitive loss when we can confirm we are the
  # worker the checkout was recorded on. A blank workspace_storage_key means
  # the checkout (if any) was never attributed to a specific worker — routing
  # fell back to the unaffinitized `chat` queue, so landing here proves
  # nothing about whether the checkout exists elsewhere. A mismatched key
  # means routing put us on the wrong worker; don't misreport that as loss.
  def record_missing_checkout!(chat_session, path)
    return if chat_session.reload.deleted?

    expected_key = chat_session.workspace_storage_key
    if expected_key.blank?
      record_refresh_failure!(chat_session, RuntimeError.new("checkout worker identity is unavailable"))
      return
    end

    current_key = WorkerStorageIdentity.key
    if expected_key != current_key
      Rails.logger.warn(
        "[ChatCodingRelayRefreshJob] chat #{chat_session.id} routed to worker #{current_key}, " \
        "but checkout recorded on #{expected_key}; leaving relay credentials untouched"
      )
      record_refresh_failure!(chat_session, RuntimeError.new("relay refresh was routed to a worker without the checkout"))
      return
    end

    message = "Coding checkout for chat #{chat_session.id} is missing on worker #{current_key} " \
              "(expected at #{path}); not re-cloning, needs manual re-attach"
    Rails.logger.error("[ChatCodingRelayRefreshJob] #{message}")

    chat_session.update_columns(
      coding_relay_refresh_status: "failed",
      coding_relay_refresh_finished_at: Time.current,
      coding_relay_refresh_failure: message.truncate(2_000),
      coding_checkout_prepare_status: WORKSPACE_LOST_STATUS,
      coding_checkout_prepare_failure: message.truncate(2_000),
      coding_checkout_prepare_finished_at: Time.current,
      coding_relay_address: nil,
      coding_relay_token: nil,
      updated_at: Time.current
    )
  end
end
