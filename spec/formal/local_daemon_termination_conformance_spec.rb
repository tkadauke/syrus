require "rails_helper"

# Conformance for LocalDaemonTermination.lean. Each writer uses a separate
# database connection, so this cannot run inside RSpec's enclosing transaction.
RSpec.describe LocalTunnelChannel, :ci_only, type: :channel do
  self.use_transactional_tests = false

  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user) }
  let(:daemon_session) do
    LocalDaemonSession.create!(chat_session: chat, user: user, auth_token: SecureRandom.hex(24))
  end

  before do
    Feature.find_or_initialize_by(slug: "local_mode").update!(category: "Labs", name: "Local Mode", enabled: true)
    stub_connection current_user: user
    allow_any_instance_of(LocalTunnelChannel).to receive(:start_heartbeat_thread)
    allow_any_instance_of(LocalTunnelChannel).to receive(:start_dispatch_thread)
    allow_any_instance_of(LocalTunnelChannel).to receive(:drain_queued_tool_calls)
  end

  after do
    unsubscribe if subscription.present? && !subscription.rejected?
    complete_memory_offboarding!(user) if user.persisted?
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def dispatched_call(id)
    LocalToolCall.create!(local_daemon_session: daemon_session, chat_session: chat,
      tool_use_id: id, tool_name: "run_command", state: "dispatched", deadline_at: 1.hour.from_now)
  end

  it "terminates an old connection's dispatched call in every replacement/result ordering" do
    daemon_session.mark_connected!(repo: "owner/repo", branch: "main", connection_id: "old")
    call = dispatched_call("replacement-race")
    writers = [
      lambda do |barrier|
        session = LocalDaemonSession.find(daemon_session.id)
        barrier.wait(:loaded)
        session.mark_connected!(repo: "owner/repo", branch: "main", connection_id: "new")
      end,
      lambda do |barrier|
        loaded_call = LocalToolCall.find(call.id)
        barrier.wait(:loaded)
        loaded_call.complete!(result: { "ok" => true })
      end
    ]

    run_concurrent_writers(writers)

    expect(LocalToolCall.find(call.id).state).to be_in(%w[completed failed])
    expect(LocalDaemonSession.find(daemon_session.id).connection_id).to eq("new")
  end

  it "terminates a dispatched call in the stale heartbeat tick despite a competing result" do
    subscribe(chat_session_id: chat.id, tunnel_token: daemon_session.auth_token)
    perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
    call = dispatched_call("stale-race")
    daemon_session.update!(last_heartbeat_at: (LocalDaemonSession::HEARTBEAT_TIMEOUT + 1.second).ago)
    connection_id = subscription.instance_variable_get(:@connection_id)
    writers = [
      lambda do |barrier|
        barrier.wait(:loaded)
        subscription.send(:check_heartbeat_timeout)
      end,
      lambda do |barrier|
        loaded_call = LocalToolCall.find(call.id)
        barrier.wait(:loaded)
        loaded_call.complete!(result: { "ok" => true })
      end
    ]

    run_concurrent_writers(writers)

    expect(LocalToolCall.find(call.id).state).to be_in(%w[completed failed])
    expect(LocalDaemonSession.find(daemon_session.id)).to be_disconnected
    expect(LocalDaemonSession::HEARTBEAT_TIMEOUT + described_class::HEARTBEAT_INTERVAL).to eq(60.seconds)
    expect(connection_id).to be_present
  end
end
