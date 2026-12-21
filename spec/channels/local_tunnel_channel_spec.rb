require "rails_helper"

RSpec.describe LocalTunnelChannel, type: :channel do
  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user) }
  let(:daemon_session) do
    LocalDaemonSession.create!(
      chat_session: chat,
      user: user,
      auth_token: "test-tunnel-token"
    )
  end

  before do
    stub_connection current_user: user
    # Prevent background threads from firing in most specs
    allow_any_instance_of(described_class).to receive(:start_heartbeat_thread)
    allow_any_instance_of(described_class).to receive(:start_dispatch_thread)
    allow_any_instance_of(described_class).to receive(:drain_queued_tool_calls)
  end

  # #unsubscribed is where stop_threads lives, and an example that returns
  # without unsubscribing never reaches it. One example below deliberately
  # runs the real heartbeat thread, and for 99 days it leaked that thread
  # into the rest of the worker's suite: a loop reloading the session every
  # 10ms that then blocked on the connection pool at teardown, so the rspec
  # process could not exit. The grader sat in total silence until its
  # 60-minute wall clock killed it -- 136 times, each one reported exit 124
  # on a suite where every example had passed. Unsubscribe here so no
  # example can leave a live channel behind.
  after do
    unsubscribe if subscription.present? && !subscription.rejected?
  rescue StandardError => e
    warn "[local_tunnel_channel_spec] cleanup failed: #{e.class}: #{e.message}"
  end

  def enable_local_mode
    feature = Feature.find_or_initialize_by(slug: "local_mode")
    feature.update!(category: "Labs", name: "Local Mode", enabled: true)
  end

  def subscribe_to(session)
    subscribe(chat_session_id: session.chat_session_id, tunnel_token: session.auth_token)
  end

  it "rejects when the local_mode feature is disabled" do
    allow(Feature).to receive(:local_mode_enabled?).and_return(false)

    subscribe_to(daemon_session)
    expect(subscription).to be_rejected
  end

  it "rejects when no matching daemon session exists" do
    enable_local_mode
    subscribe(chat_session_id: chat.id, tunnel_token: "wrong-token")
    expect(subscription).to be_rejected
  end

  it "rejects when the daemon session belongs to another user" do
    enable_local_mode
    other_user = Factories.user
    other_chat = ChatSession.create!(user: other_user)
    other_session = LocalDaemonSession.create!(
      chat_session: other_chat,
      user: other_user,
      auth_token: "other-token"
    )
    subscribe(chat_session_id: other_chat.id, tunnel_token: "other-token")
    expect(subscription).to be_rejected
  end

  it "accepts a disconnected daemon session so the CLI can reconnect" do
    enable_local_mode
    daemon_session.mark_disconnected!
    subscribe_to(daemon_session)
    expect(subscription).to be_confirmed
  end

  it "confirms subscription when feature is enabled and token matches" do
    enable_local_mode
    subscribe_to(daemon_session)
    expect(subscription).to be_confirmed
  end

  it "streams from the per-session tool-call broadcast channel" do
    enable_local_mode
    subscribe_to(daemon_session)
    expect(subscription).to have_stream_for("local_daemon_session_#{daemon_session.id}_tool_calls")
  end

  it "stops background threads and marks daemon disconnected on unsubscribe" do
    enable_local_mode
    subscribe_to(daemon_session)
    perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }

    # Unsubscribed should call mark_disconnected!
    allow_any_instance_of(described_class).to receive(:stop_threads)
    unsubscribe

    expect(daemon_session.reload.disconnected_at).not_to be_nil
  end

  it "does not let a stale unsubscribe disconnect a replacement connection" do
    enable_local_mode
    subscribe_to(daemon_session)
    perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
    daemon_session.mark_connected!(repo: "owner/repo", branch: "main", connection_id: "replacement")
    pending_call = LocalToolCall.create!(
      local_daemon_session: daemon_session,
      chat_session: chat,
      tool_use_id: "still-pending",
      tool_name: "run_command",
      state: "pending"
    )

    unsubscribe

    expect(daemon_session.reload).to be_connected
    expect(daemon_session.connection_id).to eq("replacement")
    expect(pending_call.reload.state).to eq("pending")
    expect(chat.reload.daemon_connected).to be(true)
  end

  describe "receiving messages" do
    before { enable_local_mode }

    it "marks the session connected with repo and branch on connect message" do
      subscribe_to(daemon_session)

      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "feat", "workspace_root" => "/work/repo" }

      expect(daemon_session.reload.daemon_repo).to eq("owner/repo")
      expect(daemon_session.daemon_workspace_root).to eq("/work/repo")
      expect(daemon_session.reload.daemon_branch).to eq("feat")
      expect(chat.reload.daemon_connected).to be true
      expect(chat.local_daemon_state).to eq("connected")
      expect(chat.local_daemon_repo).to eq("owner/repo")
      expect(chat.local_daemon_branch).to eq("feat")
    end

    it "transmits a connected frame on connect message" do
      subscribe_to(daemon_session)

      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }

      expect(transmissions).to include({ "type" => "connected" })
    end

    it "updates last_heartbeat_at on pong message" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }

      freeze_time do
        perform :receive, { "type" => "pong" }
        expect(daemon_session.reload.last_heartbeat_at).to be_within(1.second).of(Time.current)
      end
    end

    it "completes the matching tool call on tool_result message" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
      tool_call = LocalToolCall.create!(
        local_daemon_session: daemon_session,
        chat_session: chat,
        tool_use_id: "call-abc",
        tool_name: "read_file",
        tool_input: { path: "/repo/README.md" },
        state: "dispatched"
      )

      perform :receive, {
        "type"        => "tool_result",
        "tool_use_id" => "call-abc",
        "content"     => [{ "type" => "text", "text" => "# Project" }]
      }

      expect(tool_call.reload.state).to eq("completed")
      expect(tool_call.result).to eq([{ "type" => "text", "text" => "# Project" }])
    end

    it "fails the tool call when tool_result has no content" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
      tool_call = LocalToolCall.create!(
        local_daemon_session: daemon_session,
        chat_session: chat,
        tool_use_id: "call-xyz",
        tool_name: "run_command",
        tool_input: { command: "ls" },
        state: "dispatched"
      )

      perform :receive, { "type" => "tool_result", "tool_use_id" => "call-xyz" }

      expect(tool_call.reload.state).to eq("failed")
    end

    it "ignores tool_result for an unknown tool_use_id" do
      subscribe_to(daemon_session)
      expect {
        perform :receive, { "type" => "tool_result", "tool_use_id" => "unknown", "content" => [] }
      }.not_to raise_error
    end
  end

  describe "tool call dispatch" do
    before { enable_local_mode }

    it "drains pending tool calls on connect and transmits them" do
      subscribe_to(daemon_session)

      # Restore real drain so we can observe it
      allow_any_instance_of(described_class).to receive(:drain_queued_tool_calls).and_call_original

      tool_call = LocalToolCall.create!(
        local_daemon_session: daemon_session,
        chat_session: chat,
        tool_use_id: "call-1",
        tool_name: "list_files",
        tool_input: { path: "/repo" },
        state: "pending"
      )

      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }

      tool_call_frame = transmissions.find { |t| t["type"] == "tool_call" }
      expect(tool_call_frame).to include(
        "type"        => "tool_call",
        "tool_use_id" => "call-1",
        "tool"        => "list_files"
      )
      expect(tool_call.reload.state).to eq("dispatched")
    end

    it "does not transmit a call already claimed by another dispatch path" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      tool_call = LocalToolCall.create!(local_daemon_session: daemon_session, chat_session: chat, tool_use_id: "call-once", tool_name: "list_files", tool_input: { path: "/repo" }, state: "pending")
      expect(LocalToolCall.find(tool_call.id).dispatch!).to be(true)

      subscription.receive_from_subscription({ "type" => "dispatch", "tool_call_id" => tool_call.id })

      expect(transmissions.count { |frame| frame["tool_use_id"] == "call-once" }).to eq(0)
    end

    it "transmits only once when two dispatch paths load the same pending call" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      tool_call = LocalToolCall.create!(local_daemon_session: daemon_session, chat_session: chat, tool_use_id: "call-race", tool_name: "list_files", tool_input: { path: "/repo" }, state: "pending")
      broadcast_copy = LocalToolCall.find(tool_call.id)
      poll_copy = LocalToolCall.find(tool_call.id)

      subscription.send(:dispatch_tool_call, broadcast_copy)
      subscription.send(:dispatch_tool_call, poll_copy)

      expect(transmissions.count { |frame| frame["tool_use_id"] == "call-race" }).to eq(1)
      expect(tool_call.reload.state).to eq("dispatched")
    end

    it "transmits inside the dispatch claim's critical section" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      tool_call = LocalToolCall.create!(local_daemon_session: daemon_session, chat_session: chat, tool_use_id: "call-timeout-race", tool_name: "write_file", tool_input: { path: "/repo/file", content: "x" }, state: "pending")
      claim_open = false
      transmitted_while_claim_open = false
      allow(tool_call).to receive(:dispatch!) do |&block|
        claim_open = true
        block.call(tool_call)
        claim_open = false
        true
      end
      allow(subscription).to receive(:transmit) { transmitted_while_claim_open = claim_open }

      subscription.send(:dispatch_tool_call, tool_call)

      expect(transmitted_while_claim_open).to be(true)
    end

    it "does not dispatch a call whose requester timed out before reconnect" do
      tool_call = LocalToolCall.create!(local_daemon_session: daemon_session, chat_session: chat, tool_use_id: "call-expired", tool_name: "write_file", tool_input: { path: "/repo/file", content: "x" }, state: "pending", deadline_at: 1.second.ago)
      expect { tool_call.wait_for_result }.to raise_error(LocalToolCall::TimedOut)

      subscribe_to(daemon_session)
      allow_any_instance_of(described_class).to receive(:drain_queued_tool_calls).and_call_original
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }

      expect(transmissions.none? { |frame| frame["tool_use_id"] == "call-expired" }).to eq(true)
      expect(tool_call.reload.state).to eq("timed_out")
    end

    it "does not dispatch a call again when the daemon reconnects mid-call" do
      subscribe_to(daemon_session)
      allow_any_instance_of(described_class).to receive(:drain_queued_tool_calls).and_call_original
      tool_call = LocalToolCall.create!(local_daemon_session: daemon_session, chat_session: chat, tool_use_id: "call-reconnect", tool_name: "run_command", tool_input: { command: "sleep 1" }, state: "pending")

      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }

      expect(transmissions.count { |frame| frame["tool_use_id"] == "call-reconnect" }).to eq(1)
      expect(tool_call.reload.state).to eq("dispatched")
    end

    it "does not drain pending calls before connect or after disconnect" do
      subscribe_to(daemon_session)
      allow(subscription).to receive(:drain_queued_tool_calls)

      subscription.send(:dispatch_tick)
      expect(subscription).not_to have_received(:drain_queued_tool_calls)

      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      daemon_session.mark_disconnected!
      subscription.send(:dispatch_tick)
      expect(subscription).to have_received(:drain_queued_tool_calls).once
    end
  end

  describe "background thread execution" do
    before { enable_local_mode }

    it "checks out a connection inside the Rails executor" do
      subscribe_to(daemon_session)
      execution = []
      allow(Rails.application.executor).to receive(:wrap) do |&block|
        execution << :executor
        block.call
      end
      allow(ActiveRecord::Base.connection_pool).to receive(:with_connection) do |&block|
        execution << :connection
        block.call
      end

      subscription.send(:with_rails_context) { execution << :work }

      expect(execution).to eq(%i[executor connection work])
    end

    it "retries dispatch polling after a transient error" do
      subscribe_to(daemon_session)
      recovered = Queue.new
      attempts = 0
      allow(subscription).to receive(:start_dispatch_thread).and_call_original
      allow(subscription).to receive(:sleep)
      allow(subscription).to receive(:with_rails_context).and_yield
      allow(subscription).to receive(:dispatch_tick) do
        attempts += 1
        raise ActiveRecord::ConnectionNotEstablished, "temporary" if attempts == 1

        recovered << true
        Thread.stop
      end

      subscription.send(:start_dispatch_thread)
      Timeout.timeout(2) { recovered.pop }

      expect(attempts).to eq(2)
    ensure
      subscription.instance_variable_get(:@dispatch_thread)&.kill
    end
  end

  describe "cancel broadcast (the chat shell-command cancellation feature `!` command stop control)" do
    before { enable_local_mode }

    it "transmits cancel_tool_call for a dispatched call" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
      tool_call = LocalToolCall.create!(
        local_daemon_session: daemon_session,
        chat_session: chat,
        tool_use_id: "call-1",
        tool_name: "run_command",
        tool_input: { command: "sleep 100" },
        state: "dispatched"
      )

      subscription.receive_from_subscription({ "type" => "cancel", "tool_call_id" => tool_call.id })

      expect(transmissions).to include({ "type" => "cancel_tool_call", "tool_use_id" => "call-1" })
    end

    it "ignores a cancel broadcast for a call that hasn't been dispatched" do
      subscribe_to(daemon_session)
      tool_call = LocalToolCall.create!(
        local_daemon_session: daemon_session,
        chat_session: chat,
        tool_use_id: "call-2",
        tool_name: "run_command",
        tool_input: { command: "sleep 100" },
        state: "pending"
      )

      subscription.receive_from_subscription({ "type" => "cancel", "tool_call_id" => tool_call.id })

      expect(transmissions.none? { |t| t["type"] == "cancel_tool_call" }).to eq(true)
    end

    it "ignores a cancel broadcast for a call that already completed" do
      subscribe_to(daemon_session)
      tool_call = LocalToolCall.create!(
        local_daemon_session: daemon_session,
        chat_session: chat,
        tool_use_id: "call-3",
        tool_name: "run_command",
        tool_input: { command: "sleep 100" },
        state: "completed"
      )

      subscription.receive_from_subscription({ "type" => "cancel", "tool_call_id" => tool_call.id })

      expect(transmissions.none? { |t| t["type"] == "cancel_tool_call" }).to eq(true)
    end

    it "ignores a cancel broadcast for an unknown tool_call_id" do
      subscribe_to(daemon_session)

      expect {
        subscription.receive_from_subscription({ "type" => "cancel", "tool_call_id" => -1 })
      }.not_to raise_error
      expect(transmissions.none? { |t| t["type"] == "cancel_tool_call" }).to eq(true)
    end
  end

  describe "heartbeat timeout" do
    before { enable_local_mode }

    it "marks daemon disconnected and transmits a disconnected frame when heartbeat is stale" do
      allow_any_instance_of(described_class).to receive(:start_heartbeat_thread).and_call_original
      stub_const("#{described_class}::HEARTBEAT_INTERVAL", 0.01.seconds)

      disconnected_frame = { "type" => "disconnected", "reason" => "heartbeat_timeout" }
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
      daemon_session.update_columns(last_heartbeat_at: 2.minutes.ago, updated_at: 2.minutes.ago)
      Timeout.timeout(2) do
        sleep 0.01 until daemon_session.reload.disconnected_at.present? &&
                         transmissions.include?(disconnected_frame)
      end

      expect(daemon_session.reload.disconnected_at).not_to be_nil
      expect(transmissions).to include(disconnected_frame)

      # The thread this example started must not outlive it. Without this the
      # process it belongs to cannot exit at all.
      heartbeat = subscription.instance_variable_get(:@heartbeat_thread)
      expect(heartbeat).to be_alive
      unsubscribe
      heartbeat.join(5)
      expect(heartbeat).not_to be_alive
    end
  end
end
