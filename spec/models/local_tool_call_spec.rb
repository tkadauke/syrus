require "rails_helper"

RSpec.describe LocalToolCall, type: :model do
  let_it_be(:user)    { Factories.user }
  let_it_be(:chat)    { ChatSession.create!(user: user) }
  let_it_be(:session) { LocalDaemonSession.create!(chat_session: chat, user: user) }

  def tool_call(**attrs)
    LocalToolCall.create!({
      local_daemon_session: session,
      chat_session: chat,
      tool_use_id: SecureRandom.hex(8),
      tool_name: "read_file",
      tool_input: { path: "/repo/app/main.rb" },
      state: "pending"
    }.merge(attrs))
  end

  it "broadcasts a dispatch notification after create" do
    broadcasts = []
    allow(ActionCable.server).to receive(:broadcast) { |stream, msg| broadcasts << [stream, msg] }

    call = tool_call
    expect(broadcasts).to include([
      "local_daemon_session_#{session.id}_tool_calls",
      { type: "dispatch", tool_call_id: call.id }
    ])
  end

  describe "#dispatch!" do
    it "transitions to dispatched and records dispatched_at" do
      call = tool_call
      freeze_time do
        call.dispatch!
        expect(call.state).to eq("dispatched")
        expect(call.dispatched_at).to be_within(1.second).of(Time.current)
      end
    end

    it "only claims a pending call once" do
      call = tool_call
      stale_copy = described_class.find(call.id)

      expect(call.dispatch!).to be(true)
      expect(stale_copy.dispatch!).to be(false)
      expect(stale_copy.reload.state).to eq("dispatched")
    end

    it "keeps the claim lock held while yielding for transmission" do
      call = tool_call
      lock_held = false
      yielded_under_lock = false
      allow(call).to receive(:with_lock).and_wrap_original do |original, *args, &block|
        original.call(*args) do
          lock_held = true
          block.call
        ensure
          lock_held = false
        end
      end

      expect(call.dispatch! { yielded_under_lock = lock_held }).to be(true)

      expect(yielded_under_lock).to be(true)
    end
  end

  describe "#complete!" do
    it "transitions to completed with result" do
      call = tool_call
      call.complete!(result: [{ type: "text", text: "contents" }])
      expect(call.state).to eq("completed")
      expect(call.result).to eq([{ "type" => "text", "text" => "contents" }])
      expect(call.completed_at).not_to be_nil
    end
  end

  describe "#fail!" do
    it "transitions to failed with error message" do
      call = tool_call
      call.fail!(error: "file not found")
      expect(call.state).to eq("failed")
      expect(call.error).to eq("file not found")
      expect(call.completed_at).not_to be_nil
    end
  end

  describe "#request_cancel!" do
    it "broadcasts a cancel notification when dispatched" do
      call = tool_call(state: "dispatched")
      broadcasts = []
      allow(ActionCable.server).to receive(:broadcast) { |stream, msg| broadcasts << [ stream, msg ] }

      call.request_cancel!

      expect(broadcasts).to include([
        "local_daemon_session_#{session.id}_tool_calls",
        { type: "cancel", tool_call_id: call.id }
      ])
    end

    it "is a no-op when the call has not been dispatched yet" do
      call = tool_call(state: "pending")
      allow(ActionCable.server).to receive(:broadcast).and_call_original

      call.request_cancel!

      expect(ActionCable.server).not_to have_received(:broadcast).with(
        "local_daemon_session_#{session.id}_tool_calls", hash_including(tool_call_id: call.id)
      )
    end

    it "is a no-op once the call has already completed" do
      call = tool_call(state: "completed")
      allow(ActionCable.server).to receive(:broadcast).and_call_original

      call.request_cancel!

      expect(ActionCable.server).not_to have_received(:broadcast).with(
        "local_daemon_session_#{session.id}_tool_calls", hash_including(tool_call_id: call.id)
      )
    end
  end

  describe "#wait_for_result" do
    it "returns result when the call completes before timeout" do
      call = tool_call(deadline_at: 1.minute.from_now)
      daemon = described_class.find(call.id)
      allow(call).to receive(:sleep) do
        expect(daemon.reload.state).to eq("pending")
        daemon.complete!(result: [{ "type" => "text", "text" => "hello" }])
      end

      result = call.wait_for_result(timeout: 1.minute)
      expect(result).to eq([{ "type" => "text", "text" => "hello" }])
    end

    it "returns nil when the call fails before timeout" do
      call = tool_call(deadline_at: 1.minute.from_now)
      daemon = described_class.find(call.id)
      allow(call).to receive(:sleep) do
        expect(daemon.reload.state).to eq("pending")
        daemon.fail!(error: "boom")
      end

      result = call.wait_for_result(timeout: 1.minute)
      expect(call.state).to eq("failed")
      expect(result).to be_nil
    end

    it "raises TimedOut when the call does not complete within the timeout" do
      call = tool_call
      allow(call).to receive(:sleep) { travel 2.seconds }
      freeze_time do
        started = Time.current
        expect { call.wait_for_result(timeout: 1.second) }.to raise_error(LocalToolCall::TimedOut)
        expect(call.reload.deadline_at).to eq(started + 1.second)
      end

      expect(call.reload.state).to eq("timed_out")
      expect(call.completed_at).not_to be_nil
    end

    it "does not let a late result reopen a timed out call" do
      call = tool_call(deadline_at: 1.second.ago)

      expect { call.wait_for_result }.to raise_error(LocalToolCall::TimedOut)
      call.complete!(result: [{ "type" => "text", "text" => "late" }])

      expect(call.reload.state).to eq("timed_out")
      expect(call.result).to be_nil
    end
  end
end
