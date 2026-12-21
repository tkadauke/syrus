require "rails_helper"

# Conformance for LocalMode.lean. Each writer uses a separate database
# connection, so this cannot run inside RSpec's enclosing transaction.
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
    ChatSession.where(user_id: user.id).destroy_all
    complete_memory_offboarding!(user) if user.persisted?
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def subscribe_to_daemon
    subscribe(chat_session_id: chat.id, tunnel_token: daemon_session.auth_token)
  end

  def build_call(id, deadline_at: 1.minute.from_now)
    LocalToolCall.create!(local_daemon_session: daemon_session, chat_session: chat,
      tool_use_id: id, tool_name: "list_files", state: "pending", deadline_at: deadline_at)
  end

  it "creates a waiting call with a deadline and keeps terminal calls closed" do
    created = LocalToolCall.create!(local_daemon_session: daemon_session, chat_session: chat,
      tool_use_id: "model-lifecycle", tool_name: "list_files", state: "pending")

    expect(created.deadline_at).to be_present
    expect(created.complete!(result: { "ok" => true })).to be(true)
    expect(created.dispatch!).to be(false)
    created.send(:timeout!)
    expect(created.reload).to have_attributes(state: "completed", result: { "ok" => true })

    failed = build_call("model-failure")
    expect(failed.fail!(error: "daemon failed")).to be(true)
    expect(failed.dispatch!).to be(false)
    expect(failed.reload.state).to eq("failed")
  end

  it "linearizes competing dispatch paths to one transmission" do
    tool_call = build_call("model-dispatch-race")
    transmitted = Queue.new
    callers = 2.times.map do
      lambda do |barrier|
        copy = LocalToolCall.find(tool_call.id)
        barrier.wait(:loaded_pending)
        copy.dispatch! { transmitted << :sent }
      end
    end

    run_concurrent_writers(callers) do
      expect(transmitted.size).to eq(1)
      expect(LocalToolCall.find(tool_call.id).state).to eq("dispatched")
    end
  end

  it "finishes transmission before a concurrent requester timeout returns" do
    tool_call = build_call("model-timeout-race")
    events = Queue.new
    dispatch = lambda do |barrier|
      copy = LocalToolCall.find(tool_call.id)
      barrier.wait(:loaded)
      copy.dispatch! do
        events << :transmitted
        barrier.wait(:dispatch_lock_held)
      end
    end
    timeout = lambda do |barrier|
      copy = LocalToolCall.find(tool_call.id)
      barrier.wait(:loaded)
      barrier.wait(:dispatch_lock_held)
      copy.send(:timeout!)
      events << :requester_stopped
    end

    run_concurrent_writers([ dispatch, timeout ])

    expect(2.times.map { events.pop }).to eq(%i[transmitted requester_stopped])
    expect(LocalToolCall.find(tool_call.id).state).to eq("timed_out")
  end

  it "dispatches a pending call once through the real connect drain" do
    tool_call = build_call("model-connect")
    subscribe_to_daemon
    allow(subscription).to receive(:drain_queued_tool_calls).and_call_original

    perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
    perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }

    expect(transmissions.count { |frame| frame["tool_use_id"] == "model-connect" }).to eq(1)
    expect(tool_call.reload.state).to eq("dispatched")
  end
end
