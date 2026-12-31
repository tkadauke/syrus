require "rails_helper"

RSpec.describe LocalDaemonSession, type: :model do
  let_it_be(:user) { Factories.user }
  let_it_be(:chat) { ChatSession.create!(user: user) }

  def daemon_session(**attrs)
    LocalDaemonSession.create!({ chat_session: chat, user: user }.merge(attrs))
  end

  it "generates an auth token on create" do
    session = daemon_session
    expect(session.auth_token).to be_present
    expect(session.auth_token.length).to eq(64)
  end

  it "accepts an explicit auth token" do
    session = daemon_session(auth_token: "fixed-token")
    expect(session.auth_token).to eq("fixed-token")
  end

  it "requires a unique auth token" do
    daemon_session(auth_token: "taken")
    duplicate = LocalDaemonSession.new(chat_session: chat, user: user, auth_token: "taken")
    expect(duplicate).not_to be_valid
  end

  it "starts in connected state (disconnected_at nil)" do
    expect(daemon_session.connected?).to be true
    expect(daemon_session.disconnected?).to be false
  end

  it "reports a stale heartbeat when last_heartbeat_at is older than the timeout" do
    session = daemon_session(last_heartbeat_at: (LocalDaemonSession::HEARTBEAT_TIMEOUT + 1.second).ago)
    expect(session.heartbeat_stale?).to be true
  end

  it "does not report a stale heartbeat when last_heartbeat_at is recent" do
    session = daemon_session(last_heartbeat_at: 5.seconds.ago)
    expect(session.heartbeat_stale?).to be false
  end

  it "does not report a stale heartbeat when last_heartbeat_at is nil" do
    session = daemon_session(last_heartbeat_at: nil)
    expect(session.heartbeat_stale?).to be false
  end

  it "detects a stale persisted heartbeat from a separately loaded instance" do
    session = daemon_session(last_heartbeat_at: 5.seconds.ago)
    separately_loaded_session = described_class.find(session.id)

    session.update!(last_heartbeat_at: (LocalDaemonSession::HEARTBEAT_TIMEOUT + 1.second).ago)

    expect(separately_loaded_session.reload.heartbeat_stale?).to be true
  end

  describe "#mark_connected!" do
    it "clears disconnected_at, updates repo/branch, and broadcasts connected status", :app_events do
      session = daemon_session(disconnected_at: 1.hour.ago)

      allow(AppUserChannel).to receive(:broadcast_to).and_call_original

      session.mark_connected!(repo: "owner/repo", branch: "main")

      expect(session.reload.disconnected_at).to be_nil
      expect(session.daemon_repo).to eq("owner/repo")
      expect(session.daemon_branch).to eq("main")
      expect(chat.reload.daemon_connected).to be true
      expect(chat.daemon_repo).to eq("owner/repo")
      expect(chat.local_daemon_state).to eq("connected")
      expect(chat.local_daemon_repo).to eq("owner/repo")
      expect(chat.local_daemon_branch).to eq("main")

      expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including(
        "type" => "updated",
        "resource" => "chat",
        "id" => chat.id,
        "changed" => include("daemon"),
        "payload" => hash_including(
          "action" => "update_header",
          "chat" => hash_including(
            "local_daemon_state" => "connected",
            "local_daemon_repo" => "owner/repo",
            "local_daemon_branch" => "main"
          )
        )
      )).at_least(:once)
    end

    it "records the current channel connection" do
      session = daemon_session(disconnected_at: 1.hour.ago)

      session.mark_connected!(repo: "owner/repo", branch: "main", connection_id: "new-connection")

      expect(session.reload.connection_id).to eq("new-connection")
      expect(session.current_connection?("new-connection")).to be(true)
      expect(session.current_connection?("old-connection")).to be(false)
    end

    it "fails dispatched calls owned by a superseded connection but preserves pending calls for the replacement" do
      session = daemon_session
      session.mark_connected!(repo: "owner/repo", branch: "main", connection_id: "old-connection")
      pending_call = LocalToolCall.create!(local_daemon_session: session, chat_session: chat, tool_use_id: "p", tool_name: "run_command", state: "pending")
      dispatched_call = LocalToolCall.create!(local_daemon_session: session, chat_session: chat, tool_use_id: "d", tool_name: "run_command", state: "pending")
      dispatched_call.dispatch!

      session.mark_connected!(repo: "owner/repo", branch: "main", connection_id: "new-connection")

      expect(dispatched_call.reload).to have_attributes(
        state: "failed",
        error: "The local daemon reconnected before the command finished."
      )
      expect(pending_call.reload.state).to eq("pending")
    end

    it "does not fail dispatched calls when the same connection repeats its handshake" do
      session = daemon_session
      session.mark_connected!(repo: "owner/repo", branch: "main", connection_id: "current-connection")
      dispatched_call = LocalToolCall.create!(local_daemon_session: session, chat_session: chat, tool_use_id: "d", tool_name: "run_command", state: "pending")
      dispatched_call.dispatch!

      session.mark_connected!(repo: "owner/repo", branch: "main", connection_id: "current-connection")

      expect(dispatched_call.reload.state).to eq("dispatched")
    end
  end

  describe "#mark_disconnected!" do
    it "sets disconnected_at, marks chat disconnected, and broadcasts", :app_events do
      session = daemon_session
      session.mark_connected!(repo: "owner/repo", branch: "main")

      allow(AppUserChannel).to receive(:broadcast_to).and_call_original

      session.mark_disconnected!

      expect(session.reload.disconnected_at).not_to be_nil
      expect(chat.reload.daemon_connected).to be false
      expect(chat.local_daemon_state).to eq("disconnected")
      expect(chat.local_daemon_repo).to be_nil
      expect(chat.local_daemon_branch).to be_nil

      expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including(
        "id" => chat.id, "resource" => "chat",
        "payload" => hash_including(
          "action" => "update_header",
          "chat" => hash_including(
            "local_daemon_state" => "disconnected",
            "local_daemon_repo" => nil,
            "local_daemon_branch" => nil
          )
        )
      )).at_least(:once)
    end

    it "is idempotent when already disconnected" do
      session = daemon_session(disconnected_at: 5.minutes.ago)
      expect { session.mark_disconnected! }.not_to change { session.reload.disconnected_at }
    end

    it "does not disconnect a newer channel connection" do
      session = daemon_session
      session.mark_connected!(repo: "owner/repo", branch: "main", connection_id: "new-connection")
      pending_call = LocalToolCall.create!(local_daemon_session: session, chat_session: chat, tool_use_id: "p", tool_name: "run_command", state: "pending")

      expect(session.mark_disconnected!(connection_id: "old-connection")).to be(false)

      expect(session.reload).to be_connected
      expect(session.connection_id).to eq("new-connection")
      expect(pending_call.reload.state).to eq("pending")
      expect(chat.reload.daemon_connected).to be(true)
    end

    it "fails pending and dispatched tool calls so a waiting `!` command doesn't hang for the full backstop" do
      session = daemon_session
      pending_call = LocalToolCall.create!(local_daemon_session: session, chat_session: chat, tool_use_id: "p", tool_name: "run_command", state: "pending")
      dispatched_call = LocalToolCall.create!(local_daemon_session: session, chat_session: chat, tool_use_id: "d", tool_name: "run_command", state: "dispatched")
      completed_call = LocalToolCall.create!(local_daemon_session: session, chat_session: chat, tool_use_id: "c", tool_name: "run_command", state: "completed", result: { "exit_code" => 0 })

      session.mark_disconnected!

      expect(pending_call.reload.state).to eq("failed")
      expect(pending_call.error).to be_present
      expect(dispatched_call.reload.state).to eq("failed")
      expect(dispatched_call.error).to eq(pending_call.error)
      expect(completed_call.reload.state).to eq("completed")
    end
  end

  describe "#record_heartbeat!" do
    it "updates last_heartbeat_at" do
      session = daemon_session
      freeze_time do
        session.record_heartbeat!
        expect(session.reload.last_heartbeat_at).to be_within(1.second).of(Time.current)
      end
    end
  end

  describe "#pending_tool_calls" do
    it "returns only pending calls in creation order" do
      session = daemon_session
      first = LocalToolCall.create!(
        local_daemon_session: session,
        chat_session: chat,
        tool_use_id: "abc",
        tool_name: "read_file",
        tool_input: { path: "/tmp/a" },
        state: "pending"
      )
      LocalToolCall.create!(
        local_daemon_session: session,
        chat_session: chat,
        tool_use_id: "def",
        tool_name: "read_file",
        tool_input: { path: "/tmp/b" },
        state: "dispatched"
      )

      expect(session.pending_tool_calls.to_a).to eq([ first ])
    end
  end
end
