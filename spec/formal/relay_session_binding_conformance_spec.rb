require "rails_helper"

RSpec.describe "RelaySessionBinding model conformance" do
  cases = FormalConformance.cases("relay_session_binding")

  it "covers every ownership combination and both representative namespaces" do
    facts = cases.map { |row| row.values_at("numeric_ref", "runtime_exists", "runtime_owned", "worker_call_exists") }.uniq
    expect(facts).to match_array([ false, true ].product(*([ [ false, true ] ] * 3)))
    expect(cases.map { |row| row.fetch("worker") }.uniq).to contain_exactly("worker-a", "worker.b")
    expect(cases).to all(satisfy { |row| row.fetch("session") == (row.fetch("numeric_ref") ? "17" : "opaque-session") })
  end

  cases.each_with_index do |example, index|
    it "matches ownership and namespace case #{index}" do
      worker = example.fetch("worker")
      session_ref = example.fetch("session")
      link = RuntimeRelay::Hub::Link.new(authorized_key: worker, transmit: ->(_frame) { })
      link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker))
      if example.fetch("runtime_exists")
        user = Factories.user
        repository = Factories.repository(user:)
        owner = example.fetch("runtime_owned") ? worker : "other-worker"
        RuntimeSession.create!(id: 17, repository:, chat_session: ChatSession.create!(user:, repository:, mode: "coding"),
          workspace_ref: "/tmp/ws", provider_key: "stub", display_name: "Stub", state: "running",
          metadata: { RuntimeSession::RELAY_WORKER_METADATA_KEY => owner })
      end
      if example.fetch("worker_call_exists")
        RuntimeRelayCall.create!(call_id: "binding", worker_key: worker, session_ref:, handler_key: "ios",
          method_name: "tap", state: "completed", deadline_at: 1.minute.from_now)
      end

      pubsub = ActionCable.server.pubsub
      allow(pubsub).to receive(:broadcast).and_call_original
      data = Base64.strict_encode64("frame")
      link.receive(RuntimeRelay::Protocol.encode(:media, :frame, session: session_ref, codec: "mjpeg", ts: 1, seq: 1, key: true, data:))
      link.receive(RuntimeRelay::Protocol.encode(:bytes, :chunk, session: session_ref, data: "output"))

      delivery = have_received(:broadcast).with(example.fetch("media_name"), anything)
      if example.fetch("media_accepted")
        expect(pubsub).to delivery
      else
        expect(pubsub).not_to delivery
      end
      chunks = RuntimeRelay.for_worker(worker).read_bytes(session_ref).fetch(:chunks)
      expect(chunks.pluck(:data)).to eq(example.fetch("bytes_accepted") ? [ "output" ] : [])
      expect(RuntimeRelay::MediaBus.stream_name(worker, session_ref)).to eq(example.fetch("media_name"))
      expect(RuntimeRelay::ByteChannel.scoped(worker, session_ref)).to eq(example.fetch("byte_scope"))
    end
  end
end
