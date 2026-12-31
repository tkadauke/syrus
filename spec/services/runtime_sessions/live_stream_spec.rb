require "rails_helper"

RSpec.describe RuntimeSessions::LiveStream do
  after { described_class.reset! }

  let(:registry) { RuntimeSessions::LiveStream::Registry.new }
  let(:source) { RuntimeLiveStreamFake::Source.new }

  def read_through(viewer, sequence)
    Timeout.timeout(60, nil, "viewer never received frame #{sequence}") do
      loop do
        frame = viewer.next_frame
        break if frame.fetch("seq") == sequence
      end
    end
  end

  describe ".url_for / .source_for" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }
    let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
    let(:session) do
      RuntimeSession.create!(
        repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub",
        display_name: "Stub", state: "running", capabilities: { "stream" => "mjpeg" },
        metadata: { "relay_worker_key" => "worker-1" }
      )
    end

    it "is nil without a connected relay daemon and set while one is connected" do
      expect(described_class.url_for(session)).to be_nil

      RuntimeRelayDaemon.create!(worker_key: "worker-1", connection_id: "c", last_seen_at: Time.current, connected_at: Time.current)
      expect(described_class.url_for(session)).to eq("/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/stream")
      expect(RuntimeSessionPresenter.session_payload(session, reconcile_liveness: false)[:stream_url]).to eq(described_class.url_for(session))

      session.update!(state: "stopped")
      expect(described_class.url_for(session)).to be_nil
      expect(RuntimeSessionPresenter.session_payload(session, reconcile_liveness: false)[:stream_url]).to be_nil
    end

    it "requires the provider to declare a stream kind a codec serves" do
      RuntimeRelayDaemon.create!(worker_key: "worker-1", connection_id: "c", last_seen_at: Time.current, connected_at: Time.current)
      session.update!(capabilities: { "stream" => "h264" })

      expect(described_class.url_for(session)).to be_nil
    end

    it "resolves many sessions' stream_url with one daemon query" do
      RuntimeRelayDaemon.create!(worker_key: "worker-1", connection_id: "c", last_seen_at: Time.current, connected_at: Time.current)
      sessions = [ session ] + Array.new(2) do |i|
        RuntimeSession.create!(
          repository: repository, chat_session: chat_session, workspace_ref: "b#{i}", provider_key: "stub",
          display_name: "Stub", state: "running", capabilities: { "stream" => "mjpeg" },
          metadata: { "relay_worker_key" => "worker-1" }
        )
      end

      connected = described_class.connected_workers_for(sessions)
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("runtime_relay_daemons") }
      urls = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        sessions.map { |s| RuntimeSessionPresenter.session_payload(s, reconcile_liveness: false, connected_workers: connected)[:stream_url] }
      end

      expect(connected).to eq("worker-1" => true)
      expect(urls).to all(be_present)
      expect(queries).to be_empty
    end

    it "keeps a provider-set stream_url when there is no live source" do
      session.update!(stream_url: "https://example.test/live", metadata: {})

      expect(RuntimeSessionPresenter.session_payload(session, reconcile_liveness: false)[:stream_url]).to eq("https://example.test/live")
    end
  end

  describe "Registry" do
    it "starts a late joiner at the latest keyframe" do
      first = registry.attach(1, source)
      source.subscriptions.first.push(RuntimeLiveStreamFake.frame(1))
      source.subscriptions.first.push(RuntimeLiveStreamFake.frame(2))
      read_through(first, 2)
      late = registry.attach(1, source)

      expect(late.next_frame(timeout: 60)["seq"]).to eq(2)
      expect(late.next_frame(timeout: 0)).to be_nil
      expect(source.subscriptions.size).to eq(1)
      [ first, late ].each(&:close)
    end

    it "keeps the buffer bounded and drops the oldest delta frames" do
      # Make room for an extra frame so the viewer queue cannot mask an oversized replay.
      capacity = described_class::BUFFER_FRAMES
      stub_const("RuntimeSessions::LiveStream::VIEWER_QUEUE_CAPACITY", capacity + 1)
      viewer = registry.attach(1, source)
      sub = source.subscriptions.first
      sub.push(RuntimeLiveStreamFake.frame(0, key: true))
      last = capacity * 3
      (1..last).each { |n| sub.push(RuntimeLiveStreamFake.frame(n, key: false)) }
      read_through(viewer, last)

      late = registry.attach(1, source)
      replay = []
      while (frame = late.next_frame(timeout: 0))
        replay << frame.fetch("seq")
      end
      expect(late.dropped).to eq(0)
      expect(replay).to eq(((last - capacity + 1)..last).to_a)
    ensure
      viewer&.close
      late&.close
    end

    it "does not let a slow viewer block or starve another" do
      slow = registry.attach(1, source)
      fast = registry.attach(1, source)
      sub = source.subscriptions.first
      (1..(RuntimeSessions::LiveStream::VIEWER_QUEUE_CAPACITY * 3)).each { |n| sub.push(RuntimeLiveStreamFake.frame(n)) }
      last = RuntimeSessions::LiveStream::VIEWER_QUEUE_CAPACITY * 3

      read_through(fast, last)
      expect(slow.dropped).to be_positive
      [ slow, fast ].each(&:close)
    end

    it "stops the upstream subscription when the last viewer leaves" do
      a = registry.attach(1, source)
      b = registry.attach(1, source)
      a.close
      expect(source.subscriptions.first.closed).to be(false)
      b.close
      expect(source.subscriptions.first.closed).to be(true)
      expect(registry.viewer_count).to eq(0)
    end

    it "closing a viewer twice only releases once" do
      viewer = registry.attach(1, source)
      2.times { viewer.close }

      expect(registry.viewer_count).to eq(0)
    end

    it "enforces the per-session and global caps" do
      held = Array.new(RuntimeSessions::LiveStream::MAX_VIEWERS_PER_SESSION) { registry.attach(1, source) }
      expect { registry.attach(1, source) }.to raise_error(RuntimeSessions::LiveStream::CapacityExceeded) { |e| expect(e.scope).to eq(:session) }

      stub_const("RuntimeSessions::LiveStream::MAX_VIEWERS_TOTAL", held.size)
      expect { registry.attach(2, source) }.to raise_error(RuntimeSessions::LiveStream::CapacityExceeded) { |e| expect(e.scope).to eq(:global) }
      held.each(&:close)
      expect(registry.viewer_count).to eq(0)
    end
  end

  describe "keepalive" do
    it "calls the hook when the first viewer attaches and again each interval, only while viewers remain" do
      stub_const("RuntimeSessions::LiveStream::KEEPALIVE_INTERVAL", 0.05)
      stub_const("RuntimeSessions::LiveStream::TICK", 0.01)
      calls = Queue.new
      pump = Queue.new
      source = RuntimeLiveStreamFake::Source.new(on_empty: -> { pump << Thread.current })
      viewer = registry.attach(1, source, keepalive: -> { calls << :ping })
      second = registry.attach(1, source, keepalive: -> { calls << :other })

      3.times { expect(calls.pop(timeout: 60)).to eq(:ping) }
      viewer.close
      expect(calls.pop(timeout: 60)).to eq(:ping)
      second.close
      expect(pump.pop(timeout: 60)).to have_attributes(alive?: false)
      expect(source.subscriptions.first.closed).to be(true)
      expect(registry.viewer_count).to eq(0)
    end

    it "survives a failing hook" do
      stub_const("RuntimeSessions::LiveStream::KEEPALIVE_INTERVAL", 0.05)
      stub_const("RuntimeSessions::LiveStream::TICK", 0.01)
      attempts = Queue.new
      viewer = registry.attach(1, source, keepalive: -> { attempts << 1; raise "relay down" })
      source.subscriptions.first.push(RuntimeLiveStreamFake.frame(1))

      2.times { expect(attempts.pop(timeout: 60)).to eq(1) }
      expect(viewer.next_frame(timeout: 60)).to include("seq" => 1)
      viewer.close
    end

    describe ".keepalive_for" do
      let(:user) { Factories.user }
      let(:repository) { Factories.repository(user: user) }
      let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
      let(:session) do
        RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub",
                               display_name: "Stub", state: "running", capabilities: { "stream" => "mjpeg" })
      end

      it "is nil for a provider without a stream_keepalive hook" do
        register_stub_runtime_provider!

        expect(described_class.keepalive_for(session.id)).to be_nil
      end

      it "runs the provider's hook for a provider that defines one" do
        seen = []
        klass = Class.new(stub_runtime_provider_class) do
          define_method(:stream_keepalive) { |id| seen << id }
        end
        allow(RuntimeSessionProviders).to receive(:for).and_call_original
        allow(RuntimeSessionProviders).to receive(:for).with("stub").and_return(klass)

        described_class.keepalive_for(session.id).call

        expect(seen).to eq([ session.id ])
      end
    end
  end

  describe "Body" do
    let(:codec) { RuntimeSessions::LiveStream::Codecs.for("mjpeg") }
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }
    let(:session) do
      RuntimeSession.create!(repository: repository, workspace_ref: "a", provider_key: "stub", display_name: "Stub", state: "running")
    end

    it "releases the viewer and upstream when the client disconnects mid-stream" do
      viewer = registry.attach(session.id, source)
      source.subscriptions.first.push(RuntimeLiveStreamFake.frame(2))
      body = RuntimeSessions::LiveStream::Body.new(runtime_session_id: session.id, viewer: viewer, codec: codec, first_frame: RuntimeLiveStreamFake.frame(1))
      writes = 0

      expect do
        body.each do |_chunk|
          writes += 1
          raise Errno::EPIPE if writes == 2
        end
      end.to raise_error(Errno::EPIPE)

      expect(registry.viewer_count).to eq(0)
      expect(source.subscriptions.first.closed).to be(true)
    end

    it "checks the session state inside a scoped connection checkout" do
      viewer = registry.attach(session.id, source)
      now = 0
      body = RuntimeSessions::LiveStream::Body.new(runtime_session_id: session.id, viewer: viewer, codec: codec,
        first_frame: nil, clock: -> { now += described_class::TICK })
      source.subscriptions.first.push(RuntimeLiveStreamFake.frame(1))
      source.subscriptions.first.push(RuntimeLiveStreamFake.frame(2))
      pool = ActiveRecord::Base.connection_pool
      allow(pool).to receive(:with_connection).and_call_original

      chunks = []
      body.each do |chunk|
        expect(pool).to have_received(:with_connection).at_least(:once)
        chunks << chunk
        session.update!(state: "stopped")
      end

      expect(chunks).to eq([ codec.encode(RuntimeLiveStreamFake.frame(1)) ])
      expect(registry.viewer_count).to eq(0)
    end

    it "ends when the source goes idle" do
      viewer = registry.attach(session.id, source)
      ticks = [ 0, 0, RuntimeSessions::LiveStream::IDLE_TIMEOUT + 1 ]
      clock = -> { ticks.size > 1 ? ticks.shift : ticks.first }
      body = RuntimeSessions::LiveStream::Body.new(runtime_session_id: session.id, viewer: viewer, codec: codec, first_frame: RuntimeLiveStreamFake.frame(1), clock: clock)

      chunks = []
      body.each { |chunk| chunks << chunk }

      expect(chunks.size).to eq(1)
      expect(registry.viewer_count).to eq(0)
    end
  end
end
