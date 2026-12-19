class LocalToolCall < ApplicationRecord
  STATES = %w[ pending dispatched completed failed timed_out ].freeze

  # How long to wait for a daemon response before failing the tool call.
  RESPONSE_TIMEOUT = 30.seconds
  RESPONSE_POLL_INTERVAL = 0.1.seconds

  belongs_to :local_daemon_session
  belongs_to :chat_session

  validates :tool_use_id, :tool_name, :state, presence: true
  validates :state, inclusion: { in: STATES }

  before_validation :set_default_deadline, on: :create

  after_create_commit :notify_channel

  scope :pending, -> { where(state: "pending") }
  scope :dispatched, -> { where(state: "dispatched") }
  scope :terminal, -> { where(state: %w[completed failed timed_out]) }

  def dispatch!
    with_lock do
      now = Time.current
      return false unless state == "pending" && deadline_at.present? && deadline_at > now

      update!(state: "dispatched", dispatched_at: now)
      # Keep timeout! excluded until the daemon has received the call. If the
      # requester reaches its deadline concurrently, it waits here and can
      # only give up after this transmission finishes.
      yield self if block_given?
    end
    true
  end

  def complete!(result:)
    transition_to_terminal!("completed", result: result)
  end

  def fail!(error:)
    transition_to_terminal!("failed", error: error)
  end

  # Asks the daemon to interrupt this call mid-flight (the chat shell-command cancellation feature's `!` command
  # cancel control). Only meaningful once the daemon has actually started
  # working on it -- LocalTunnelChannel#receive_from_subscription re-checks
  # state is still "dispatched" before transmitting, so a call that already
  # completed/failed between this broadcast and delivery is a silent no-op.
  def request_cancel!
    return unless state == "dispatched"

    ActionCable.server.broadcast(stream_name, { type: "cancel", tool_call_id: id })
  end

  def wait_for_result(timeout: RESPONSE_TIMEOUT)
    shorten_deadline_to!(Time.current + timeout)
    loop do
      reload
      return result if state == "completed"
      return nil if state.in?(%w[failed timed_out])
      if Time.current > deadline_at
        timeout!
        raise LocalToolCall::TimedOut
      end
      sleep RESPONSE_POLL_INTERVAL
    end
  end

  class TimedOut < StandardError; end

  private

  def shorten_deadline_to!(requested_deadline)
    with_lock do
      update!(deadline_at: requested_deadline) if deadline_at.nil? || requested_deadline < deadline_at
    end
  end

  def timeout!
    with_lock do
      return if state.in?(%w[completed failed timed_out])

      update!(state: "timed_out", completed_at: Time.current)
    end
  end

  def transition_to_terminal!(terminal_state, attributes)
    with_lock do
      return false if state.in?(%w[completed failed timed_out])

      update!(**attributes, state: terminal_state, completed_at: Time.current)
    end
    true
  end

  def set_default_deadline
    self.deadline_at ||= RESPONSE_TIMEOUT.from_now
  end

  def notify_channel
    ActionCable.server.broadcast(stream_name, { type: "dispatch", tool_call_id: id })
  end

  def stream_name
    "local_daemon_session_#{local_daemon_session_id}_tool_calls"
  end
end
