require "rails_helper"

RSpec.describe RuntimeRelay::Daemon do
  include RuntimeRelayFake

  let(:key) { "mac-worker-1" }
  let(:handlers) { {} }
  let(:fake_registry) do
    h = handlers
    Class.new do
      define_singleton_method(:fetch) { |k| h[k.to_s] }
      define_singleton_method(:keys) { h.keys }
    end
  end
  let(:transports) { [] }
  let(:connector) do
    lambda do |_url, _token|
      transport = RuntimeRelayFake::LoopbackTransport.new(authorized_key: key)
      transports << transport
      transport
    end
  end

  def build(**overrides)
    described_class.new(**{
      url: "wss://syrus.example/cable/runtime_relay", token: "tok", worker_key: key, connector: connector,
      capabilities: { "os" => [ "macos" ], "runtime" => [ "ios_simulator" ] }, registry: fake_registry,
      sleeper: ->(_s) { sleep 0.01 }, ping_interval: 5.0
    }.merge(overrides))
  end

  describe ".validate_url!" do
    it "requires TLS for anything that is not loopback" do
      expect { described_class.validate_url!("ws://syrus.example/cable") }.to raise_error(described_class::InsecureTransport)
      expect { described_class.validate_url!("http://10.0.0.5/cable") }.to raise_error(described_class::InsecureTransport)
      expect { described_class.validate_url!("ftp://localhost/") }.to raise_error(described_class::InsecureTransport)
      expect(described_class.validate_url!("wss://syrus.example/cable").host).to eq("syrus.example")
      expect(described_class.validate_url!("ws://127.0.0.1:3000/cable").host).to eq("127.0.0.1")
      expect(described_class.validate_url!("ws://localhost:3000/cable").host).to eq("localhost")
      expect(described_class.validate_url!("ws://[::1]:3000/cable").host).to eq("[::1]")
    end

    it "is enforced at construction" do
      expect { build(url: "ws://syrus.example/cable") }.to raise_error(described_class::InsecureTransport)
    end
  end

  it "handshakes, serves RPCs end to end and records the daemon" do
    handlers["ios"] = ->(method, params, context) { { "method" => method, "echo" => params["x"], "session" => context.session } }
    daemon = build
    with_daemon(daemon) do
      wait_until { transports.first&.link&.ready? }
      pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
      relay = RuntimeRelay.for_worker(key)
      expect(relay).to be_connected
      expect(relay.handlers).to eq([ "ios" ])
      expect(relay.capabilities).to include("os" => [ "macos" ])

      result = relay.call("ios", "tap", { x: 5 }, session: "s1", deadline: 3)
      expect(result).to eq("method" => "tap", "echo" => 5, "session" => "s1")
    ensure
      pumper&.stop
    end
  end

  it "cancels a detached context when the connection drops, and exposes media outbox pressure" do
    detached = Queue.new
    pressure = Queue.new
    handlers["ios"] = lambda do |_method, _params, context|
      context.detach!
      detached << context
      pressure << context.media_pressure
      { "ok" => true }
    end
    daemon = build
    with_daemon(daemon) do
      wait_until { transports.first&.link&.ready? }
      pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
      RuntimeRelay.for_worker(key).call("ios", "go", {}, session: "s1", deadline: 3)
      context = detached.pop
      expect(context).not_to be_cancelled
      expect(pressure.pop).to eq(queued: 0, capacity: described_class::MEDIA_OUTBOX_CAPACITY, dropped: 0)

      transports.first.instance_variable_get(:@inbox) << :closed
      wait_until { context.cancelled? }
      expect(context).to be_cancelled
    ensure
      pumper&.stop
    end
  end

  it "returns structured errors for unknown handlers, handler failures and RemoteError" do
    handlers["ios"] = lambda do |method, _params, _context|
      raise RuntimeRelay::RemoteError.new("no such device", code: "device_missing", retryable: true) if method == "remote"

      raise "boom"
    end
    with_daemon(build) do
      wait_until { transports.first&.link&.ready? }
      pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
      relay = RuntimeRelay.for_worker(key)

      expect { relay.call("missing", "x", {}, deadline: 3) }.to raise_error(RuntimeRelay::RemoteError) { |e| expect(e.code).to eq("unknown_handler") }
      expect { relay.call("ios", "remote", {}, deadline: 3) }.to raise_error(RuntimeRelay::RemoteError) { |e|
        expect(e).to have_attributes(code: "device_missing", retryable: true)
      }
      expect { relay.call("ios", "other", {}, deadline: 3) }.to raise_error(RuntimeRelay::RemoteError, /boom/)
    ensure
      pumper&.stop
    end
  end

  it "enforces the deadline on the daemon and on the caller" do
    cancelled_seen = Queue.new
    handlers["ios"] = lambda do |_m, _p, context|
      sleep 0.02 until context.cancelled?
      cancelled_seen << true
    end
    with_daemon(build) do
      wait_until { transports.first&.link&.ready? }
      pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect { RuntimeRelay.for_worker(key).call("ios", "slow", {}, deadline: 0.4) }.to raise_error(RuntimeRelay::DeadlineExceeded)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
      # Cooperative deadline: the handler is told to stop, never interrupted.
      expect(cancelled_seen.pop(timeout: 2)).to be(true)
    ensure
      pumper&.stop
    end
  end

  it "answers overloaded when more requests are in flight than it allows" do
    gate = Queue.new
    handlers["ios"] = ->(_m, _p, _c) { gate.pop(timeout: 3) }
    daemon = build(max_inflight: 1)
    with_daemon(daemon) do
      wait_until { transports.first&.link&.ready? }
      transport = transports.first
      2.times { |i| transport.link.receive(RuntimeRelay::Protocol.encode(:ctl, :ping)) if i.zero? }
      # Feed requests straight to the daemon side of the wire.
      %w[r1 r2].each do |id|
        transport.instance_variable_get(:@inbox) << RuntimeRelay::Protocol.encode(:rpc, :request, id: id, handler: "ios",
          method: "m", deadline_ms: 3000)
      end
      wait_until { transport.sent.any? { |raw| raw.include?("overloaded") } }
      gate << :go
    end
  end

  it "reconnects with backoff after the connection drops" do
    delays = []
    sleeper = ->(seconds) { delays << seconds; sleep 0.01 }
    daemon = build(sleeper: sleeper, backoff: described_class::Backoff.new(base: 1.0, max: 8.0, jitter: 0.0))
    with_daemon(daemon) do
      wait_until { transports.first&.link&.ready? }
      transports.first.instance_variable_get(:@inbox) << :closed
      wait_until { transports.size >= 2 && transports.last.link.ready? }
      transports.last.instance_variable_get(:@inbox) << :closed
      wait_until { transports.size >= 3 && transports.last.link.ready? }
      expect(RuntimeRelayDaemon.find_by!(worker_key: key)).to be_connected
    end
    expect(delays.first(2)).to eq([ 1.0, 1.0 ]) # reset after each successful handshake
  end

  it "releases in-flight slots on disconnect even when a handler ignores cancellation" do
    release = Queue.new
    handlers["ios"] = lambda do |method, _p, _c|
      method == "stuck" ? release.pop(timeout: 10) : "ok"
    end
    daemon = build(max_inflight: 1)
    with_daemon(daemon) do
      wait_until { transports.first&.link&.ready? }
      first = transports.first
      first.instance_variable_get(:@inbox) << RuntimeRelay::Protocol.encode(:rpc, :request, id: "stuck1", handler: "ios",
        method: "stuck", deadline_ms: 60_000)
      wait_until { daemon.instance_variable_get(:@inflight).size == 1 }
      first.instance_variable_get(:@inbox) << :closed

      wait_until { transports.size >= 2 && transports.last.link.ready? }
      expect(daemon.instance_variable_get(:@inflight)).to be_empty
      second = transports.last
      second.instance_variable_get(:@inbox) << RuntimeRelay::Protocol.encode(:rpc, :request, id: "fresh", handler: "ios",
        method: "quick", deadline_ms: 3000)
      wait_until { second.sent.any? { |raw| raw.include?("fresh") } }
      expect(second.sent.join).not_to include("overloaded")
      expect(second.sent.join).not_to include("stuck1")
    ensure
      release << :go
    end
  end

  it "does not let an abandoned handler emit media or bytes onto the reconnected transport" do
    release = Queue.new
    emitted = Queue.new
    handlers["ios"] = lambda do |_method, _p, context|
      release.pop(timeout: 10)
      context.emit_media(codec: "mjpeg", ts: 1, key: true, data: "stale-frame")
      context.emit_bytes("stale-bytes")
      emitted << :done
      "late"
    end
    daemon = build
    with_daemon(daemon) do
      wait_until { transports.first&.link&.ready? }
      first = transports.first
      first.instance_variable_get(:@inbox) << RuntimeRelay::Protocol.encode(:rpc, :request, id: "stuck1", handler: "ios",
        method: "stuck", session: "s1", deadline_ms: 60_000)
      wait_until { daemon.instance_variable_get(:@inflight).size == 1 }
      first.instance_variable_get(:@inbox) << :closed

      wait_until { transports.size >= 2 && transports.last.link.ready? }
      release << :go
      expect(emitted.pop(timeout: 5)).to eq(:done)
      sleep 0.3 # several receive ticks so any queued frame would have been flushed
      sent = transports.last.sent.join
      expect(sent).not_to include(Base64.strict_encode64("stale-frame"))
      expect(sent).not_to include("stale-bytes")
    end
  end

  it "backs off exponentially while the relay stays down and never exceeds the cap" do
    backoff = described_class::Backoff.new(base: 0.5, max: 4.0, jitter: 0.0)
    expect(Array.new(6) { backoff.next_delay }).to eq([ 0.5, 1.0, 2.0, 4.0, 4.0, 4.0 ])
    backoff.reset
    expect(backoff.next_delay).to eq(0.5)
  end

  it "keeps retrying a failing connector, then stops on authentication failure without retrying" do
    attempts = 0
    flaky = lambda do |_url, _token|
      attempts += 1
      raise IOError, "connection refused" if attempts < 3

      transport = RuntimeRelayFake::LoopbackTransport.new(authorized_key: "someone-else")
      transport
    end
    daemon = build(connector: flaky)
    expect { daemon.run }.to raise_error(described_class::AuthenticationFailed)
    expect(attempts).to eq(3)
  end

  it "reports an unauthorized connect from the transport as fatal" do
    daemon = build(connector: ->(_u, _t) { raise described_class::AuthenticationFailed, "bad token" })
    expect { daemon.run }.to raise_error(described_class::AuthenticationFailed, "bad token")
  end

  it "bounds the media outbox, dropping the oldest frames" do
    daemon = build
    (described_class::MEDIA_OUTBOX_CAPACITY + 10).times do |i|
      daemon.emit_media(session: "s1", codec: "mjpeg", ts: i, key: i.zero?, data: "frame#{i}")
    end
    expect(daemon.media_dropped).to eq(10)
  end

  it "allocates unique, ordered media sequence numbers across concurrent emitters" do
    daemon = build
    outbox = daemon.instance_variable_get(:@media_outbox)
    gate = Queue.new
    threads = Array.new(8) do
      Thread.new do
        gate.pop
        20.times { daemon.emit_media(session: "s1", codec: "mjpeg", ts: 1, key: false, data: "x") }
      end
    end
    8.times { gate << true }
    threads.each(&:join)
    seqs = []
    while (frame = outbox.pop(timeout: 0))
      seqs << JSON.parse(frame)["seq"]
    end
    # The bounded outbox drops the oldest frames; what remains is the contiguous, ordered tail.
    expect(seqs).to eq(((160 - seqs.size)...160).to_a)
    expect(seqs.size).to eq(described_class::MEDIA_OUTBOX_CAPACITY)
  end

  it "streams media and bytes emitted by a handler to the hub" do
    handlers["ios"] = lambda do |_m, _p, context|
      context.emit_bytes("log line\n")
      context.emit_media(codec: "mjpeg", ts: 5, key: true, data: "jpeg")
      :started
    end
    with_daemon(build) do
      wait_until { transports.first&.link&.ready? }
      pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
      subscription = RuntimeRelay.for_worker(key).subscribe_media("s1")
      expect(RuntimeRelay.for_worker(key).call("ios", "start", {}, session: "s1", deadline: 3)).to eq("started")
      frame = subscription.next_frame(timeout: 2)
      expect(Base64.strict_decode64(frame["data"])).to eq("jpeg")
      wait_until { RuntimeRelay.for_worker(key).read_bytes("s1")[:chunks].any? }
      expect(RuntimeRelay.for_worker(key).read_bytes("s1")[:chunks].first[:data]).to eq("log line\n")
    ensure
      subscription&.close
      pumper&.stop
    end
  end
end
