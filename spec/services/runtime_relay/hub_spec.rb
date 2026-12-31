require "rails_helper"

RSpec.describe RuntimeRelay::Hub::Link do
  include RuntimeRelayFake

  let(:key) { "mac-worker-1" }
  let(:sent) { [] }
  let(:closed) { [] }
  let(:link) { described_class.new(authorized_key: key, transmit: ->(json) { sent << JSON.parse(json) }, closer: ->(reason) { closed << reason }) }

  def runtime_session_on(worker_key)
    user = Factories.user
    repository = Factories.repository(user: user)
    RuntimeSession.create!(
      repository: repository, chat_session: ChatSession.create!(user: user, repository: repository, mode: "coding"),
      workspace_ref: "/tmp/ws", provider_key: "stub", display_name: "Stub", state: "running",
      metadata: { RuntimeSession::RELAY_WORKER_METADATA_KEY => worker_key }
    )
  end

  def hello(worker_key: key, **extra)
    RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker_key, capabilities: { "os" => [ "macos" ] },
      handlers: [ "ios" ], sessions: [ "s1" ], **extra)
  end

  describe "authentication" do
    it "accepts a hello for the authorized worker and records the daemon" do
      link.receive(hello)
      expect(sent.last).to include("ch" => "ctl", "t" => "welcome")
      daemon = RuntimeRelayDaemon.find_by!(worker_key: key)
      expect(daemon).to be_connected
      expect(daemon.capabilities).to eq("os" => [ "macos" ])
      expect(daemon.handlers).to eq([ "ios" ])
    end

    it "rejects a hello claiming another worker" do
      link.receive(hello(worker_key: "other-worker"))
      expect(sent.last).to include("t" => "error", "code" => "unauthorized")
      expect(closed).to eq([ "unauthorized" ])
      expect(RuntimeRelayDaemon.where(worker_key: "other-worker")).to be_empty
    end

    it "rejects any frame before hello" do
      link.receive(RuntimeRelay::Protocol.encode(:ctl, :ping))
      expect(sent.last).to include("code" => "protocol_error")
      expect(link).to be_closed
    end

    it "closes the link on a malformed frame" do
      link.receive(hello)
      link.receive("{not json")
      expect(sent.last).to include("t" => "error", "code" => "protocol_error")
      expect(link).to be_closed
      expect(RuntimeRelayDaemon.find_by!(worker_key: key)).not_to be_connected
    end

    it "refuses a revoked worker" do
      RuntimeRelayDaemon.create!(worker_key: key, revoked_at: Time.current)
      link.receive(hello)
      expect(sent.last).to include("code" => "unauthorized")
    end
  end

  describe "channels" do
    before do
      link.receive(hello)
      # The server addressed session "s1" to this worker, which binds it.
      RuntimeRelayCall.create!(call_id: "bind-s1", worker_key: key, handler_key: "h", method_name: "m",
        session_ref: "s1", state: "completed", deadline_at: 1.minute.from_now)
    end

    it "publishes media frames to subscribers in any process" do
      # The test adapter registers subscribers asynchronously. Deliver inline so
      # the first frame cannot race registration on the event loop.
      allow(ActionCable.server).to receive(:pubsub).and_return(ActionCable::SubscriptionAdapter::Inline.new(ActionCable.server))
      subscription = RuntimeRelay.for_worker(key).subscribe_media("s1")
      link.receive(RuntimeRelay::Protocol.encode(:media, :frame, session: "s1", codec: "mjpeg", ts: 1, seq: 7, key: true,
        data: Base64.strict_encode64("jpg")))
      frame = subscription.next_frame(timeout: 1)
      expect(frame).to include("codec" => "mjpeg", "seq" => 7, "key" => true)
      expect(Base64.strict_decode64(frame["data"])).to eq("jpg")
    ensure
      subscription&.close
    end

    it "drops media and bytes for a session the server did not bind to this worker" do
      subscription = RuntimeRelay.for_worker(key).subscribe_media("victim")
      link.receive(RuntimeRelay::Protocol.encode(:media, :frame, session: "victim", codec: "mjpeg", ts: 1, seq: 1, key: true,
        data: Base64.strict_encode64("x")))
      link.receive(RuntimeRelay::Protocol.encode(:bytes, :chunk, session: "victim", data: "forged\n"))
      expect(subscription.next_frame(timeout: 0.2)).to be_nil
      expect(RuntimeRelayChunk.where(session_ref: "#{key}/victim")).to be_empty
    ensure
      subscription&.close
    end

    it "drops frames for a RuntimeSession assigned to another worker" do
      session = runtime_session_on("someone-else")
      link.receive(RuntimeRelay::Protocol.encode(:bytes, :chunk, session: session.id.to_s, data: "forged\n"))
      expect(RuntimeRelayChunk.where(session_ref: "#{key}/#{session.id}")).to be_empty
    end

    it "accepts frames for a RuntimeSession assigned to this worker" do
      session = runtime_session_on(key)
      link.receive(RuntimeRelay::Protocol.encode(:bytes, :chunk, session: session.id.to_s, data: "ok\n"))
      expect(RuntimeRelayChunk.where(session_ref: "#{key}/#{session.id}").count).to eq(1)
    end

    it "never exposes one worker's frames under another worker's identical opaque session ref" do
      RuntimeRelayCall.create!(call_id: "other-s1", worker_key: "someone-else", session_ref: "s1", handler_key: "h",
        method_name: "m", state: "completed", deadline_at: 1.minute.from_now)
      link.receive(RuntimeRelay::Protocol.encode(:bytes, :chunk, session: "s1", data: "mine\n"))
      expect(RuntimeRelay.for_worker(key).read_bytes("s1")[:chunks].size).to eq(1)
      expect(RuntimeRelay.for_worker("someone-else").read_bytes("s1")[:chunks]).to be_empty
    end

    it "stores byte chunks readable by cursor" do
      3.times { |i| link.receive(RuntimeRelay::Protocol.encode(:bytes, :chunk, session: "s1", data: "line #{i}\n")) }
      first = RuntimeRelay.for_worker(key).read_bytes("s1", cursor: 0, limit: 2)
      expect(first[:chunks].map { |c| c[:data] }).to eq([ "line 0\n", "line 1\n" ])
      rest = RuntimeRelay.for_worker(key).read_bytes("s1", cursor: first[:cursor])
      expect(rest[:chunks].map { |c| c[:data] }).to eq([ "line 2\n" ])
      expect(RuntimeRelay.for_worker(key).read_bytes("s1", cursor: rest[:cursor])[:chunks]).to be_empty
    end

    it "ignores a response for a call owned by another worker" do
      other = RuntimeRelayCall.create!(call_id: "foreign", worker_key: "someone-else", handler_key: "h", method_name: "m",
        state: "dispatched", deadline_at: 1.minute.from_now)
      link.receive(RuntimeRelay::Protocol.encode(:rpc, :response, id: "foreign", ok: true, result: { a: 1 }))
      expect(other.reload.state).to eq("dispatched")
    end
  end

  describe "rpc dispatch" do
    before { link.receive(hello) }

    def enqueue(id, deadline: 1.minute.from_now)
      RuntimeRelayCall.create!(call_id: id, worker_key: key, handler_key: "ios", method_name: "tap", params: { "x" => 1 }, deadline_at: deadline)
    end

    it "bounds in-flight calls and keeps the rest pending (backpressure)" do
      (RuntimeRelay::MAX_INFLIGHT_RPCS + 3).times { |i| enqueue("c#{i}") }
      link.pump
      expect(RuntimeRelayCall.where(state: "dispatched").count).to eq(RuntimeRelay::MAX_INFLIGHT_RPCS)
      expect(RuntimeRelayCall.where(state: "pending").count).to eq(3)

      link.receive(RuntimeRelay::Protocol.encode(:rpc, :response, id: "c0", ok: true, result: { done: true }))
      link.pump
      expect(RuntimeRelayCall.find_by!(call_id: "c0")).to have_attributes(state: "completed", result: { "value" => { "done" => true } })
      expect(RuntimeRelayCall.where(state: "pending").count).to eq(2)
    end

    it "leaves calls pending when this process booted before the ownership column existed" do
      enqueue("pre-expand-process")
      allow(RuntimeRelayCall).to receive(:column_names).and_return(RuntimeRelayCall.column_names - [ "connection_id" ])

      link.pump

      expect(RuntimeRelayCall.find_by!(call_id: "pre-expand-process").state).to eq("pending")
      expect(sent.map { |frame| frame["t"] }).not_to include("request")
    end

    it "expires overdue calls and tells the daemon to cancel the dispatched ones" do
      enqueue("late", deadline: 0.3.seconds.from_now)
      link.pump
      expect(sent.map { |f| f["t"] }).to include("request")
      sleep 0.35
      link.pump
      expect(RuntimeRelayCall.find_by!(call_id: "late").state).to eq("expired")
      expect(sent.last).to include("t" => "cancel", "id" => "late")
    end

    it "fails in-flight calls with a Disconnected error when the daemon goes away" do
      enqueue("inflight")
      link.pump
      link.disconnected!
      call = RuntimeRelayCall.find_by!(call_id: "inflight")
      expect(call.state).to eq("failed")
      expect(call.error["code"]).to eq("disconnected")
    end

    it "does not fail calls dispatched by the connection that superseded it" do
      newer = described_class.new(authorized_key: key, transmit: ->(_json) { })
      newer.receive(hello)
      enqueue("new-connection-call")
      newer.pump

      call = RuntimeRelayCall.find_by!(call_id: "new-connection-call")
      expect(call).to have_attributes(state: "dispatched", connection_id: newer.connection_id)

      link.disconnected!

      expect(call.reload.state).to eq("dispatched")
    end

    it "closes a superseded link when the daemon reconnects elsewhere" do
      newer = described_class.new(authorized_key: key, transmit: ->(_json) { }, closer: ->(_reason) { })
      newer.receive(hello)
      link.pump
      expect(closed).to eq([ "superseded" ])
    end
  end
end
