require "rails_helper"

RSpec.describe LocalTunnelChannel, type: :channel do
  let_it_be(:user) { Factories.user }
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
  end

  # Gate the real worker at its polling boundary. Each release completes
  # one iteration before the worker announces its next wait.
  def start_worker(worker)
    @waiting = Queue.new
    @resume = Queue.new
    allow_any_instance_of(described_class).to receive(worker).and_call_original
    allow_any_instance_of(described_class).to receive(:sleep) do
      @waiting << Thread.current
      @resume.pop
    end
    subscribe_to(daemon_session)
    @worker = wait_for_poll
  end

  def wait_for_poll
    @waiting.pop(timeout: 60) || raise("Channel worker did not reach the next poll")
  end

  def poll
    @resume << true
    wait_for_poll
  end

  after do
    unsubscribe if subscription.present? && !subscription.rejected?
  ensure
    @worker&.kill&.join(60)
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
    pending_call = daemon_session.dispatch_tool_call!("run_command", { command: "ls" })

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
      tool_call = daemon_session.dispatch_tool_call!("read_file", { path: "/repo/README.md" })
      expect(tool_call.dispatch!).to be(true)

      perform :receive, {
        "type"        => "tool_result",
        "tool_use_id" => tool_call.tool_use_id,
        "content"     => [{ "type" => "text", "text" => "# Project" }]
      }

      expect(tool_call.reload.state).to eq("completed")
      expect(tool_call.result).to eq([{ "type" => "text", "text" => "# Project" }])
    end

    it "fails the tool call when tool_result has no content" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
      tool_call = daemon_session.dispatch_tool_call!("run_command", { command: "ls" })
      expect(tool_call.dispatch!).to be(true)

      perform :receive, { "type" => "tool_result", "tool_use_id" => tool_call.tool_use_id }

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

      tool_call = daemon_session.dispatch_tool_call!("list_files", { path: "/repo" })

      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }

      tool_call_frame = transmissions.find { |t| t["type"] == "tool_call" }
      expect(tool_call_frame).to include(
        "type"        => "tool_call",
        "tool_use_id" => tool_call.tool_use_id,
        "tool"        => "list_files"
      )
      expect(tool_call.reload.state).to eq("dispatched")
    end

    it "does not transmit a call already claimed by another dispatch path" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      tool_call = daemon_session.dispatch_tool_call!("list_files", { path: "/repo" })
      expect(LocalToolCall.find(tool_call.id).dispatch!).to be(true)

      subscription.receive_from_subscription({ "type" => "dispatch", "tool_call_id" => tool_call.id })

      expect(transmissions.count { |frame| frame["tool_use_id"] == tool_call.tool_use_id }).to eq(0)
    end

    it "transmits only once when two dispatch paths load the same pending call" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      tool_call = daemon_session.dispatch_tool_call!("list_files", { path: "/repo" })
      broadcast_copy = LocalToolCall.find(tool_call.id)
      poll_copy = LocalToolCall.find(tool_call.id)

      # Both deliveries see a pending snapshot, even after the first claim.
      allow(LocalToolCall).to receive(:find_by).and_call_original
      allow(LocalToolCall).to receive(:find_by).with(id: tool_call.id).and_return(broadcast_copy, poll_copy)
      2.times { subscription.receive_from_subscription("type" => "dispatch", "tool_call_id" => tool_call.id) }

      expect(transmissions.count { |frame| frame["tool_use_id"] == tool_call.tool_use_id }).to eq(1)
      expect(tool_call.reload.state).to eq("dispatched")
    end

    it "transmits inside the dispatch claim's critical section" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      tool_call = daemon_session.dispatch_tool_call!("write_file", { path: "/repo/file", content: "x" })
      claim_open = false
      allow(LocalToolCall).to receive(:find_by).and_call_original
      allow(LocalToolCall).to receive(:find_by).with(id: tool_call.id).and_return(tool_call)
      allow(tool_call).to receive(:dispatch!).and_wrap_original do |dispatch, &transmit|
        dispatch.call do |claimed|
          claim_open = true
          transmit.call(claimed)
        ensure
          claim_open = false
        end
      end
      allow(subscription).to receive(:transmit).and_wrap_original do |original, frame|
        expect(claim_open).to be(true) if frame[:tool_use_id] == tool_call.tool_use_id
        original.call(frame)
      end

      subscription.receive_from_subscription("type" => "dispatch", "tool_call_id" => tool_call.id)
      expect(transmissions).to include(a_hash_including("tool_use_id" => tool_call.tool_use_id))
    end

    it "does not dispatch a call whose requester timed out before reconnect" do
      tool_call = daemon_session.dispatch_tool_call!("write_file", { path: "/repo/file", content: "x" }, timeout: -1.second)
      expect { tool_call.wait_for_result }.to raise_error(LocalToolCall::TimedOut)

      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }

      expect(transmissions.none? { |frame| frame["tool_use_id"] == tool_call.tool_use_id }).to eq(true)
      expect(tool_call.reload.state).to eq("timed_out")
    end

    it "does not dispatch a call again when the daemon reconnects mid-call" do
      subscribe_to(daemon_session)
      tool_call = daemon_session.dispatch_tool_call!("run_command", { command: "sleep 1" })

      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }

      expect(transmissions.count { |frame| frame["tool_use_id"] == tool_call.tool_use_id }).to eq(1)
      expect(tool_call.reload.state).to eq("dispatched")
    end

    it "does not drain pending calls before connect or after disconnect" do
      start_worker(:start_dispatch_thread)
      pending = daemon_session.dispatch_tool_call!("list_files", { path: "/repo" })
      poll
      expect(pending.reload.state).to eq("pending")

      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      expect(pending.reload.state).to eq("dispatched")
      daemon_session.mark_disconnected!
      later = daemon_session.dispatch_tool_call!("list_files", { path: "/repo" })
      poll
      expect(later.reload.state).to eq("pending")
    end
  end

  describe "background thread execution" do
    before { enable_local_mode }

    it "checks out a connection inside the Rails executor" do
      start_worker(:start_dispatch_thread)
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      pending = daemon_session.dispatch_tool_call!("list_files", { path: "/repo" })
      context = []
      allow(subscription).to receive(:transmit).and_wrap_original do |original, frame|
        context << [ Rails.application.executor.active?, ActiveRecord::Base.connection_pool.active_connection? ]
        original.call(frame)
      end

      poll
      expect(pending.reload.state).to eq("dispatched")
      expect(context).to include([ true, be_truthy ])
    end

    it "retries dispatch polling after a transient error" do
      start_worker(:start_dispatch_thread)
      perform :receive, { "type" => "connect", "repo" => "r", "branch" => "b" }
      pending = daemon_session.dispatch_tool_call!("list_files", { path: "/repo" })
      pool = ActiveRecord::Base.connection_pool
      unavailable = true
      allow(pool).to receive(:with_connection).and_wrap_original do |original, **kwargs, &block|
        raise ActiveRecord::ConnectionNotEstablished if Thread.current == @worker && unavailable

        original.call(**kwargs, &block)
      end
      poll
      expect(pending.reload.state).to eq("pending")
      unavailable = false
      poll # Release the error backoff.
      poll
      expect(pending.reload.state).to eq("dispatched")
      expect(transmissions).to include(a_hash_including("tool_use_id" => pending.tool_use_id))
    end
  end

  describe "cancel broadcast (the chat shell-command cancellation feature `!` command stop control)" do
    before { enable_local_mode }

    it "transmits cancel_tool_call for a dispatched call" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
      tool_call = daemon_session.dispatch_tool_call!("run_command", { command: "sleep 100" })
      expect(tool_call.dispatch!).to be(true)

      subscription.receive_from_subscription({ "type" => "cancel", "tool_call_id" => tool_call.id })

      expect(transmissions).to include({ "type" => "cancel_tool_call", "tool_use_id" => tool_call.tool_use_id })
    end

    it "ignores a cancel broadcast for a call that hasn't been dispatched" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
      tool_call = daemon_session.dispatch_tool_call!("run_command", { command: "sleep 100" })

      subscription.receive_from_subscription({ "type" => "cancel", "tool_call_id" => tool_call.id })

      expect(transmissions.none? { |t| t["type"] == "cancel_tool_call" }).to eq(true)
    end

    it "ignores a cancel broadcast for a call that already completed" do
      subscribe_to(daemon_session)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
      tool_call = daemon_session.dispatch_tool_call!("run_command", { command: "sleep 100" })
      expect(tool_call.dispatch!).to be(true)
      tool_call.complete!(result: [])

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
      start_worker(:start_heartbeat_thread)
      perform :receive, { "type" => "connect", "repo" => "owner/repo", "branch" => "main" }
      travel 2.minutes do
        poll
        expect(daemon_session.reload.disconnected_at).to be_present
        expect(transmissions).to include({ "type" => "disconnected", "reason" => "heartbeat_timeout" })
      end

      expect(@worker).to be_alive
      unsubscribe
      expect(@worker.join(60)).to equal(@worker), "Heartbeat worker did not exit after unsubscribe"
      expect(@worker).not_to be_alive
    end
  end
end
