require "rails_helper"

RSpec.describe RuntimeRelay::Daemon do
  include RuntimeRelayFake

  # Inject inbound frames through the fake transport, including a dropped socket.
  class ScriptedTransport < RuntimeRelayFake::LoopbackTransport
    def deliver(frame) = @inbox << frame
    def disconnect = deliver(:closed)
    def request(**fields) = deliver(RuntimeRelay::Protocol.encode(:rpc, :request, **fields))
    def frames = sent.map { |raw| RuntimeRelay::Protocol.decode(raw) }
  end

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
      transport = ScriptedTransport.new(authorized_key: key)
      transports << transport
      transport
    end
  end

  def build(**overrides)
    described_class.new(**{
      url: "wss://syrus.example/cable/runtime_relay", token: "tok", worker_key: key, connector: connector,
      capabilities: { "os" => [ "macos" ], "runtime" => [ "ios_simulator" ] }, registry: fake_registry,
      sleeper: ->(_s) { }, ping_interval: 5.0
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
      wait_until(timeout: 60) { transports.first&.link&.ready? }
      pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
      relay = RuntimeRelay.for_worker(key)
      expect(relay).to be_connected
      expect(relay.handlers).to eq([ "ios" ])
      expect(relay.capabilities).to include("os" => [ "macos" ])

      result = relay.call("ios", "tap", { x: 5 }, session: "s1", deadline: 60)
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
      wait_until(timeout: 60) { transports.first&.link&.ready? }
      pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
      RuntimeRelay.for_worker(key).call("ios", "go", {}, session: "s1", deadline: 60)
      context = detached.pop
      expect(context).not_to be_cancelled
      expect(pressure.pop).to eq(queued: 0, capacity: described_class::MEDIA_OUTBOX_CAPACITY, dropped: 0)

      transports.first.disconnect
      wait_until(timeout: 60) { context.cancelled? }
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
      wait_until(timeout: 60) { transports.first&.link&.ready? }
      pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
      relay = RuntimeRelay.for_worker(key)

      expect { relay.call("missing", "x", {}, deadline: 60) }.to raise_error(RuntimeRelay::RemoteError) { |e| expect(e.code).to eq("unknown_handler") }
      expect { relay.call("ios", "remote", {}, deadline: 60) }.to raise_error(RuntimeRelay::RemoteError) { |e|
        expect(e).to have_attributes(code: "device_missing", retryable: true)
      }
      expect { relay.call("ios", "other", {}, deadline: 60) }.to raise_error(RuntimeRelay::RemoteError) { |error| expect(error.code).to eq("handler_error") }
    ensure
      pumper&.stop
    end
  end

  it "enforces the deadline on the daemon and on the caller" do
    started = Queue.new
    release = Queue.new
    cancelled_seen = Queue.new
    handlers["ios"] = lambda do |_m, _p, context|
      started << context
      release.pop
      cancelled_seen << context.cancelled?
    end

    # Hold the caller's wall clock still so only the daemon can expire the RPC.
    freeze_time do
      with_daemon(build) do
        wait_until(timeout: 60) { transports.first&.link&.ready? }
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }
        pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
        caller = Thread.new do
          Thread.current.report_on_exception = false
          RuntimeRelay.for_worker(key).call("ios", "slow", {}, deadline: 0.4)
        end

        context = started.pop(timeout: 60)
        expect(context).to be_present, "daemon never started the handler"
        expect(context.remaining).to be_within(0.001).of(0.4)
        now += 0.5
        Timeout.timeout(60, nil, "daemon did not report deadline expiry") do
          expect { caller.value }.to raise_error(RuntimeRelay::DeadlineExceeded)
        end
        release << true
        expect(cancelled_seen.pop(timeout: 60)).to be(true)
      ensure
        release << true
        caller&.kill if caller&.alive?
        pumper&.stop
      end
    end
  end

  it "answers overloaded when more requests are in flight than it allows" do
    gate = Queue.new
    handlers["ios"] = ->(_m, _p, _c) { gate.pop(timeout: 60) }
    daemon = build(max_inflight: 1)
    with_daemon(daemon) do
      wait_until(timeout: 60) { transports.first&.link&.ready? }
      transport = transports.first
      # Feed requests straight to the daemon side of the wire.
      %w[r1 r2].each do |id|
        transport.request(id: id, handler: "ios",
          method: "m", deadline_ms: 3000)
      end
      wait_until(timeout: 60) { transport.frames.any? { |frame| frame.dig("error", "code") == "overloaded" } }
    ensure
      gate << :go
    end
  end

  it "reconnects with backoff after the connection drops" do
    delays = []
    sleeper = ->(seconds) { delays << seconds }
    daemon = build(sleeper: sleeper, backoff: described_class::Backoff.new(base: 1.0, max: 8.0, jitter: 0.0))
    with_daemon(daemon) do
      wait_until(timeout: 60) { transports.first&.link&.ready? }
      transports.first.disconnect
      wait_until(timeout: 60) { transports.size >= 2 && transports.last.link.ready? }
      transports.last.disconnect
      wait_until(timeout: 60) { transports.size >= 3 && transports.last.link.ready? }
      expect(RuntimeRelayDaemon.find_by!(worker_key: key)).to be_connected
    end
    expect(delays.first(2)).to eq([ 1.0, 1.0 ]) # reset after each successful handshake
  end

  it "releases in-flight slots on disconnect even when a handler ignores cancellation" do
    started = Queue.new
    release = Queue.new
    handlers["ios"] = lambda do |method, _p, _c|
      next "ok" unless method == "stuck"

      started << true
      release.pop
    end
    daemon = build(max_inflight: 1)
    with_daemon(daemon) do
      wait_until(timeout: 60) { transports.first&.link&.ready? }
      first = transports.first
      first.request(id: "stuck1", handler: "ios",
        method: "stuck", deadline_ms: 60_000)
      expect(started.pop(timeout: 60)).to be(true), "stuck handler never began"
      first.disconnect

      wait_until(timeout: 60) { transports.size >= 2 && transports.last.link.ready? }
      second = transports.last
      second.request(id: "fresh", handler: "ios",
        method: "quick", deadline_ms: 3000)
      response = wait_until(timeout: 60) { second.frames.find { |frame| frame["id"] == "fresh" } }
      expect(response).to include("ok" => true, "result" => "ok")
      expect(second.frames.pluck("id")).not_to include("stuck1")
    ensure
      release << :go
    end
  end

  it "does not let an abandoned handler emit media or bytes onto the reconnected transport" do
    started = Queue.new
    release = Queue.new
    emitted = Queue.new
    handlers["ios"] = lambda do |_method, _p, context|
      started << true
      release.pop
      context.emit_media(codec: "mjpeg", ts: 1, key: true, data: "stale-frame")
      context.emit_bytes("stale-bytes")
      emitted << :done
      "late"
    end
    daemon = build
    with_daemon(daemon) do
      wait_until(timeout: 60) { transports.first&.link&.ready? }
      first = transports.first
      first.request(id: "stuck1", handler: "ios",
        method: "stuck", session: "s1", deadline_ms: 60_000)
      expect(started.pop(timeout: 60)).to be(true), "stuck handler never began"
      first.disconnect

      wait_until(timeout: 60) { transports.size >= 2 && transports.last.link.ready? }
      release << :go
      expect(emitted.pop(timeout: 60)).to eq(:done)
      daemon.emit_media(session: "s1", codec: "mjpeg", ts: 2, key: true, data: "fresh-frame")
      second = transports.last
      wait_until(timeout: 60) { second.frames.any? { |frame| frame["data"] == Base64.strict_encode64("fresh-frame") } }
      expect(second.frames.pluck("data")).not_to include(Base64.strict_encode64("stale-frame"))
      expect(second.frames.pluck("data")).not_to include("stale-bytes")
    ensure
      release << :go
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
    failure = described_class::AuthenticationFailed.new("bad token")
    daemon = build(connector: ->(_u, _t) { raise failure })
    expect { daemon.run }.to raise_error(described_class::AuthenticationFailed) { |error| expect(error).to equal(failure) }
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
    gate = Queue.new
    threads = Array.new(8) do
      Thread.new do
        gate.pop
        20.times { daemon.emit_media(session: "s1", codec: "mjpeg", ts: 1, key: false, data: "x") }
      end
    end
    8.times { gate << true }
    threads.each(&:join)
    # Drain the bounded backlog over the wire before inspecting its ordered tail.
    capacity = described_class::MEDIA_OUTBOX_CAPACITY
    expect(daemon.media_pressure).to include(queued: capacity)
    with_daemon(daemon) do
      frames = wait_until(timeout: 60) do
        media = transports.first&.frames&.select { |frame| frame["ch"] == "media" }
        media if media && media.size >= capacity
      end
      expect(frames.pluck("seq")).to eq(((160 - capacity)...160).to_a)
    end
  end

  it "streams media and bytes emitted by a handler to the hub" do
    handlers["ios"] = lambda do |_m, _p, context|
      context.emit_bytes("log line\n")
      context.emit_media(codec: "mjpeg", ts: 5, key: true, data: "jpeg")
      :started
    end
    with_daemon(build) do
      wait_until(timeout: 60) { transports.first&.link&.ready? }
      pumper = RuntimeRelayFake::Pumper.new(transports.first.link)
      subscription = RuntimeRelay.for_worker(key).subscribe_media("s1")
      expect(RuntimeRelay.for_worker(key).call("ios", "start", {}, session: "s1", deadline: 60)).to eq("started")
      frame = subscription.next_frame(timeout: 60)
      expect(Base64.strict_decode64(frame["data"])).to eq("jpeg")
      wait_until(timeout: 60) { RuntimeRelay.for_worker(key).read_bytes("s1")[:chunks].any? }
      expect(RuntimeRelay.for_worker(key).read_bytes("s1")[:chunks].first[:data]).to eq("log line\n")
    ensure
      subscription&.close
      pumper&.stop
    end
  end
end
