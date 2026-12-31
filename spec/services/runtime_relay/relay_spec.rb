require "rails_helper"

RSpec.describe RuntimeRelay do
  include RuntimeRelayFake

  let(:key) { "mac-worker-1" }

  def connect_daemon(worker_key, capabilities: {}, sessions: [])
    link = RuntimeRelay::Hub::Link.new(authorized_key: worker_key, transmit: ->(_json) { }, closer: ->(_r) { })
    link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker_key, capabilities: capabilities, handlers: [ "h" ], sessions: sessions))
    link
  end

  it "uses a stable worker-scoped row for provider resource locks" do
    names = []
    allow(BootstrapLock).to receive(:fetch!).and_wrap_original do |original, name|
      names << name
      original.call(name)
    end

    expect(RuntimeRelay.with_worker_resource_lock(key) { :locked }).to eq(:locked)
    expect(names).to eq([ "runtime-relay-resource/#{key}" ])
  end

  describe RuntimeRelay::Credential do
    it "authorizes only the worker it was minted for" do
      token = described_class.issue(key)
      expect(described_class.verify!(token)).to eq(key)
    end

    it "rejects missing, forged, tampered and expired credentials" do
      token = described_class.issue(key)
      expect { described_class.verify!(nil) }.to raise_error(described_class::Invalid)
      expect { described_class.verify!("garbage") }.to raise_error(described_class::Invalid)
      expect { described_class.verify!(token.reverse) }.to raise_error(described_class::Invalid)
      expired = described_class.issue(key, expires_in: 1.second)
      travel(2.seconds) { expect { described_class.verify!(expired) }.to raise_error(described_class::Invalid) }
    end

    it "does not accept another purpose's signed message" do
      other = Rails.application.message_verifier("something_else").generate({ "worker_key" => key })
      expect { described_class.verify!(other) }.to raise_error(described_class::Invalid)
    end

    it "rejects a revoked worker" do
      token = described_class.issue(key)
      RuntimeRelayDaemon.create!(worker_key: key, revoked_at: Time.current)
      expect { described_class.verify!(token) }.to raise_error(described_class::Invalid)
    end

    it "compares worker keys in constant time form" do
      expect(described_class.matches_worker?("abc", "abc")).to be(true)
      expect(described_class.matches_worker?("abc", "abd")).to be(false)
      expect(described_class.matches_worker?("abc", "abcd")).to be(false)
    end
  end

  describe "cross-process RPC routing" do
    it "delivers a call made in one process through the link held by another" do
      frames = Queue.new
      link = RuntimeRelay::Hub::Link.new(authorized_key: key, transmit: ->(json) { frames << JSON.parse(json) }, closer: ->(_r) { })
      link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: key, handlers: [ "h" ]))
      frames.pop # welcome

      # The "web process" owning the daemon connection answers requests...
      owner = Thread.new do
        Thread.current.report_on_exception = false
        request = nil
        until request
          link.pump
          frame = (frames.pop(timeout: 0.02) rescue nil)
          request = frame if frame && frame["t"] == "request"
        end
        link.receive(RuntimeRelay::Protocol.encode(:rpc, :response, id: request["id"], ok: true, result: { "from" => "owner", "echo" => request["params"] }))
      end
      # ...while this "other process" only knows the database.
      result = RuntimeRelay.for_worker(key).call("h", "ping", { a: 1 }, deadline: 60)
      expect(owner.join(60)).to be(owner), "relay owner did not finish"
      expect(result).to eq("from" => "owner", "echo" => { "a" => 1 })
    end

    it "raises Disconnected instead of hanging when no daemon is connected" do
      expect { RuntimeRelay.for_worker("never-seen").call("h", "m") }.to raise_error(RuntimeRelay::Disconnected)
      connect_daemon(key).disconnected!
      expect { RuntimeRelay.for_worker(key).call("h", "m") }.to raise_error(RuntimeRelay::Disconnected)
    end

    it "applies backpressure when too many calls queue up" do
      connect_daemon(key)
      RuntimeRelay::MAX_PENDING_RPCS.times do |i|
        RuntimeRelayCall.create!(call_id: "q#{i}", worker_key: key, handler_key: "h", method_name: "m", deadline_at: 1.minute.from_now)
      end
      expect { RuntimeRelay.for_worker(key).call("h", "m", {}, deadline: 1) }.to raise_error(RuntimeRelay::Overloaded)
    end

    it "rejects oversize params and non-positive deadlines before queuing anything" do
      connect_daemon(key)
      big = { blob: "x" * (RuntimeRelay::MAX_RPC_PARAMS_BYTES + 1) }
      expect { RuntimeRelay.for_worker(key).call("h", "m", big) }.to raise_error(RuntimeRelay::Protocol::Error)
      expect { RuntimeRelay.for_worker(key).call("h", "m", {}, deadline: 0) }.to raise_error(ArgumentError)
      expect(RuntimeRelayCall.count).to eq(0)
    end

    it "times out when the owner never answers" do
      freeze_time do
        connect_daemon(key)
        caller = Thread.new do
          Thread.current.report_on_exception = false
          RuntimeRelay.for_worker(key).call("h", "m", {}, deadline: 0.3)
        end
        call = wait_until(timeout: 60) { RuntimeRelayCall.for_worker(key).first }
        expect(call.state).to eq("pending")
        expect(call.deadline_at).to be_within(0.000001).of(Time.current + 0.3)

        travel 1.second
        Timeout.timeout(60, nil, "unanswered RPC did not expire") do
          expect { caller.value }.to raise_error(RuntimeRelay::DeadlineExceeded)
        end
        expect(call.reload.state).to eq("expired")
      ensure
        caller&.kill if caller&.alive?
      end
    end
  end

  describe RuntimeRelay::Liveness do
    it "is live for a connected daemon, inconclusive when recently gone, dead after a long absence" do
      link = connect_daemon(key)
      expect(described_class.for_worker(key)).to be_live
      link.disconnected!
      expect(described_class.for_worker(key)).to be_inconclusive
      expect(described_class.for_worker(key).message).to include("reconnects automatically")
      RuntimeRelayDaemon.find_by!(worker_key: key).update!(last_seen_at: 1.hour.ago, disconnected_at: 1.hour.ago)
      expect(described_class.for_worker(key)).to be_dead
      expect(described_class.for_worker("nobody")).to be_dead
    end

    it "treats a daemon that stopped heartbeating as disconnected" do
      connect_daemon(key)
      RuntimeRelayDaemon.find_by!(worker_key: key).update!(last_seen_at: 2.minutes.ago)
      expect(described_class.for_worker(key)).to be_inconclusive
    end
  end

  describe RuntimeRelay::WorkerSelector do
    let_it_be(:repository) { Factories.repository(user: Factories.user) }

    def create_session(worker_key, name, state: "running")
      RuntimeSession.create!(repository: repository, workspace_ref: name, provider_key: "stub", display_name: name, state: state,
        metadata: { RuntimeSession::RELAY_WORKER_METADATA_KEY => worker_key })
    end

    it "balances sequential assignments across workers from persisted ownership" do
      caps = { "os" => [ "macos" ] }
      connect_daemon("mac-a", capabilities: caps)
      connect_daemon("mac-b", capabilities: caps)
      picks = 4.times.map do |i|
        worker = described_class.select({ "os" => "macos" }).worker_key
        create_session(worker, "s#{i}")
        worker
      end
      expect(picks).to eq(%w[mac-a mac-b mac-a mac-b])
    end

    it "honours the wildcard capability a worker may advertise" do
      connect_daemon("mac-any", capabilities: { "os" => [ "macos" ], "runtime" => [ described_class::WILDCARD ] })
      expect(described_class.select({ "os" => "macos", "runtime" => "ios_simulator" }).worker_key).to eq("mac-any")
    end

    it "requires every dimension to match" do
      connect_daemon("mac-x", capabilities: { "os" => [ "macos" ] })
      expect(described_class.select({ "os" => "macos", "runtime" => "ios_simulator" })).to be_nil
    end

    it "selects connected workers satisfying the capability requirement" do
      connect_daemon("mac-1", capabilities: { "os" => [ "macos" ], "runtime" => [ "ios_simulator" ] })
      connect_daemon("mac-2", capabilities: { "os" => [ "macos" ], "runtime" => [ "ios_simulator" ] })
      connect_daemon("mac-no-sim", capabilities: { "os" => [ "macos" ] })
      connect_daemon("linux-1", capabilities: { "os" => [ "linux" ] })
      gone = connect_daemon("mac-gone", capabilities: { "os" => [ "macos" ], "runtime" => [ "ios_simulator" ] })
      gone.disconnected!
      2.times { |i| create_session("mac-1", "load-#{i}") }
      create_session("mac-2", "stopped", state: "stopped")

      requirement = { "os" => "macos", "runtime" => "ios_simulator" }
      expect(described_class.candidates(requirement).map(&:worker_key)).to eq(%w[mac-1 mac-2])
      expect(described_class.select(requirement).worker_key).to eq("mac-2") # fewest sessions
      expect(described_class.select(requirement, prefer: "mac-1").worker_key).to eq("mac-1")
      expect(described_class.select(requirement, prefer: "mac-gone").worker_key).to eq("mac-2")
      expect(described_class.select({ "os" => "macos", "runtime" => "android" })).to be_nil
    end
  end

  describe RuntimeRelay::ByteChannel do
    it "keeps only the newest chunks and reports truncation to a slow reader" do
      (RuntimeRelay::BYTES_RETAINED_CHUNKS + 5).times { |i| described_class.append("w", "s", "c#{i}") }
      expect(RuntimeRelayChunk.where(session_ref: "w/s").count).to eq(RuntimeRelay::BYTES_RETAINED_CHUNKS)
      stale = described_class.read("w", "s", cursor: 1)
      expect(stale[:truncated]).to be(true)
      expect(stale[:chunks].first[:seq]).to eq(6)
      expect(described_class.read("w", "s", cursor: 0)[:truncated]).to be(false)
    end
  end

  describe "byte chunk key capacity" do
    it "declares a session_ref column wide enough for the maximum worker key plus session reference" do
      limit = RuntimeRelayChunk.columns_hash["session_ref"].limit
      expect(limit).to be >= (128 + 1 + 255)
      worker_key = "w" * 128
      ref = "s" * 255
      RuntimeRelay::ByteChannel.append(worker_key, ref, "x")
      expect(RuntimeRelay::ByteChannel.read(worker_key, ref)[:chunks].size).to eq(1)
    end
  end

  describe "worker isolation of identical opaque session refs" do
    it "keeps byte chunks and media streams separate per worker" do
      RuntimeRelay::ByteChannel.append("a", "s1", "from-a")
      RuntimeRelay::ByteChannel.append("b", "s1", "from-b")
      expect(RuntimeRelay::ByteChannel.read("a", "s1")[:chunks].map { |c| c[:data] }).to eq(%w[from-a])
      expect(RuntimeRelay::ByteChannel.read("b", "s1")[:chunks].map { |c| c[:data] }).to eq(%w[from-b])
      expect(RuntimeRelay::MediaBus.stream_name("a", "s1")).not_to eq(RuntimeRelay::MediaBus.stream_name("b", "s1"))
    end
  end

  describe RuntimeRelay::MediaBus do
    it "returns a media subscription only once the pub/sub adapter has confirmed it" do
      registering = Thread::Queue.new
      # An adapter that registers the subscriber after `subscribe` returns, as
      # the async one does from its thread pool; it drops frames until then.
      allow(ActionCable.server.pubsub).to receive(:subscribe).and_wrap_original do |original, *arguments|
        Thread.new { registering.pop && original.call(*arguments) }
      end
      subscribing = Thread.new { RuntimeRelay.for_worker(key).subscribe_media("s1") }

      expect(subscribing.join(0.2)).to be_nil, "subscribe_media returned before the adapter confirmed the subscription"
      registering << :register
      subscription = subscribing.value
      RuntimeRelay::MediaBus.publish(key, "s1", { "codec" => "mjpeg", "seq" => 1, "key" => true, "data" => "x" })

      expect(subscription.next_frame(timeout: 1)).to include("seq" => 1)
    ensure
      registering&.push(:register)
      subscription&.close
    end
  end

  describe RuntimeRelay::BoundedQueue do
    it "drops the oldest entry when full and never grows past capacity" do
      queue = described_class.new(3)
      5.times { |i| queue.push(i) }
      expect(queue.size).to eq(3)
      expect(queue.dropped).to eq(2)
      expect([ queue.pop, queue.pop, queue.pop ]).to eq([ 2, 3, 4 ])
      expect(queue.pop(timeout: 0)).to be_nil
    end

    it "wakes a blocked reader on close" do
      queue = described_class.new(1)
      reader = Thread.new { queue.pop }
      Timeout.timeout(60, nil, "reader never blocked") { Thread.pass until reader.status == "sleep" }
      queue.close
      expect(reader.join(60)).to be(reader), "close did not wake the reader"
      expect(reader.value).to be_nil
    end
  end

  describe RuntimeRelay::HandlerRegistry do
    after { described_class.unregister("spec_handler") }

    it "registers handlers by key without any provider knowledge" do
      handler = ->(*) { :ok }
      described_class.register("spec_handler", handler)
      expect(described_class.fetch("spec_handler")).to equal(handler)
      expect(described_class.keys).to include("spec_handler")
      expect { described_class.register("bad key", handler) }.to raise_error(ArgumentError)
      expect { described_class.register("x", :not_callable) }.to raise_error(ArgumentError)
    end
  end
end
