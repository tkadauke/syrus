class LocalDaemonSession < ApplicationRecord
  HEARTBEAT_TIMEOUT = 45.seconds

  belongs_to :chat_session
  belongs_to :user

  has_many :tool_calls, class_name: "LocalToolCall", dependent: :destroy

  before_validation :default_auth_token, on: :create

  validates :auth_token, presence: true, uniqueness: true

  scope :connected, -> { where(disconnected_at: nil) }
  scope :disconnected, -> { where.not(disconnected_at: nil) }

  def connected? = disconnected_at.nil?
  def disconnected? = !connected?

  def heartbeat_stale?
    # Use last_heartbeat_at when available; fall back to updated_at so a daemon
    # that never responds to pings is eventually considered stale.
    baseline = last_heartbeat_at || updated_at
    baseline < HEARTBEAT_TIMEOUT.ago
  end

  def pending_tool_calls
    tool_calls.where(state: "pending").order(:created_at)
  end

  def dispatch_tool_call!(tool_name, arguments, timeout: LocalToolCall::RESPONSE_TIMEOUT)
    tool_calls.create!(
      chat_session: chat_session,
      tool_use_id: SecureRandom.uuid,
      tool_name: tool_name,
      tool_input: arguments,
      state: "pending",
      deadline_at: Time.current + timeout
    )
  end

  def mark_connected!(repo:, branch:, connection_id: SecureRandom.uuid, workspace_root: nil)
    with_lock do
      now = Time.current
      fail_superseded_tool_calls! if self.connection_id.present? && self.connection_id != connection_id
      update!(
        daemon_repo: repo,
        daemon_workspace_root: workspace_root.presence,
        daemon_branch: branch,
        connection_id: connection_id,
        last_heartbeat_at: now,
        disconnected_at: nil
      )
      chat_session.update!(
        daemon_connected: true,
        daemon_repo: repo,
        daemon_branch: branch,
        local_daemon_state: "connected",
        local_daemon_repo: repo,
        local_daemon_branch: branch
      )
      chat_session.broadcast_daemon_status("connected", repo: repo, branch: branch)
    end
  end

  def mark_disconnected!(connection_id: nil)
    with_lock do
      return false if disconnected?
      return false if connection_id && self.connection_id != connection_id

      fail_outstanding_tool_calls!
      update!(disconnected_at: Time.current, connection_id: nil)
      chat_session.update!(
        daemon_connected: false,
        local_daemon_state: "disconnected",
        local_daemon_repo: nil,
        local_daemon_branch: nil
      )
      chat_session.broadcast_daemon_status("disconnected")
    end
    true
  end

  def current_connection?(candidate_connection_id)
    connected? && connection_id == candidate_connection_id
  end

  def record_heartbeat!
    update!(last_heartbeat_at: Time.current)
  end

  private

  def default_auth_token
    self.auth_token ||= SecureRandom.hex(32)
  end

  # A `!` command's LocalToolCall can wait up to ChatShellCommandJob::MAX_RUNTIME_SECONDS
  # (24h) for a result, so an outstanding call must be failed fast on
  # disconnect rather than left to time out on its own -- otherwise a dropped
  # daemon connection would wedge the chat's single-in-flight-command lock for
  # the rest of that window.
  def fail_outstanding_tool_calls!
    tool_calls.where(state: %w[pending dispatched]).find_each do |call|
      call.fail!(error: "Local daemon disconnected before the command finished.")
    end
  end

  def fail_superseded_tool_calls!
    tool_calls.where(state: "dispatched").find_each do |call|
      call.fail!(error: "The local daemon reconnected before the command finished.")
    end
  end
end
