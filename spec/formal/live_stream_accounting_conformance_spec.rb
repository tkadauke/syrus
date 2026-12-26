require "rails_helper"

# Interleaving conformance for LiveStreamAccounting.lean. The registry is
# process-local and uses Ruby mutexes, so these writers do not need database
# connections except for the response body's terminal-session check.
RSpec.describe "live-stream accounting model conformance", :ci_only do
  let(:registry) { RuntimeSessions::LiveStream::Registry.new }
  let(:source) { RuntimeLiveStreamFake::Source.new }

  after { RuntimeSessions::LiveStream.reset! }

  it "admits only one of two simultaneous viewers at a cap of one" do
    stub_const("RuntimeSessions::LiveStream::MAX_VIEWERS_TOTAL", 1)
    viewers = Queue.new
    failures = Queue.new
    attach = lambda do |session_id|
      lambda do |barrier|
        barrier.wait(:attach)
        viewers << registry.attach(session_id, source)
      rescue RuntimeSessions::LiveStream::CapacityExceeded => error
        failures << error.scope
      end
    end

    run_concurrent_writers([ attach.call(1), attach.call(2) ], checkout_connections: false)

    expect(viewers.size).to eq(1)
    expect(failures.size).to eq(1)
    expect(failures.pop).to eq(:global)
    expect(registry.viewer_count).to eq(1)
    expect(registry.instance_variable_get(:@channels).values.sum(&:viewer_count)).to eq(1)
    viewer = viewers.pop
    run_concurrent_writers([ ->(barrier) { barrier.wait(:close); viewer.close },
      ->(barrier) { barrier.wait(:close); viewer.close } ], checkout_connections: false)
    expect(registry.viewer_count).to eq(0)
  end

  it "keeps total equal to reservations while distinct channels close concurrently" do
    stub_const("RuntimeSessions::LiveStream::MAX_VIEWERS_TOTAL", 2)
    viewers = [ registry.attach(1, source), registry.attach(2, source) ]
    channels = registry.instance_variable_get(:@channels)

    expect(registry.viewer_count).to eq(channels.values.sum(&:viewer_count)).and eq(2)

    run_concurrent_writers(viewers.map do |viewer|
      ->(barrier) { barrier.wait(:close_channels); viewer.close }
    end, checkout_connections: false)

    expect(registry.viewer_count).to eq(channels.values.sum(&:viewer_count)).and eq(0)
  end

  it "admits only one simultaneous viewer to a session at its cap" do
    stub_const("RuntimeSessions::LiveStream::MAX_VIEWERS_TOTAL", 2)
    stub_const("RuntimeSessions::LiveStream::MAX_VIEWERS_PER_SESSION", 1)
    viewers = Queue.new
    failures = Queue.new
    attach = lambda do |barrier|
      barrier.wait(:attach)
      viewers << registry.attach(1, source)
    rescue RuntimeSessions::LiveStream::CapacityExceeded => error
      failures << error.scope
    end

    run_concurrent_writers([ attach, attach ], checkout_connections: false)

    expect(viewers.size).to eq(1)
    expect(failures.pop).to eq(:session)
    expect(registry.viewer_count).to eq(1)
    expect(registry.instance_variable_get(:@channels).values.sum(&:viewer_count)).to eq(1)
    viewers.pop.close
  end

  it "never attaches a viewer to the channel being stopped at the last-close boundary" do
    first = registry.attach(1, source)
    replacement = Queue.new

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:boundary); first.close },
      ->(barrier) { barrier.wait(:boundary); replacement << registry.attach(1, source) }
    ], checkout_connections: false)

    viewer = replacement.pop
    channels = registry.instance_variable_get(:@channels).values
    expect(registry.viewer_count).to eq(1)
    expect(channels.sum(&:viewer_count)).to eq(1)
    expect(channels).to all(satisfy { |channel| !channel.instance_variable_get(:@stopped) })
    viewer.close
    expect(registry.viewer_count).to eq(0)
    expect(source.subscriptions).to all(satisfy(&:closed))
  end

  it "releases a failed add reservation while another viewer remains attached" do
    existing = registry.attach(1, source)
    channel = registry.instance_variable_get(:@channels).values.first
    allow(channel).to receive(:add).and_raise("add failed")

    expect { registry.attach(1, source) }.to raise_error("add failed")

    expect(registry.viewer_count).to eq(1)
    expect(channel.viewer_count).to eq(1)
    existing.close
    expect(registry.viewer_count).to eq(0)
  end

  it "finishes a response body after the session becomes terminal" do
    user = Factories.user
    repository = Factories.repository(user: user)
    session = RuntimeSession.create!(repository: repository, workspace_ref: "live-accounting",
      provider_key: "stub", display_name: "Stub", state: "running")
    viewer = registry.attach(session.id, source)
    body = RuntimeSessions::LiveStream::Body.new(runtime_session_id: session.id, viewer: viewer,
      codec: RuntimeSessions::LiveStream::Codecs.for("mjpeg"), first_frame: nil)

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:body); body.each { |_chunk| nil } },
      ->(barrier) { barrier.wait(:body); session.update!(state: "stopped") }
    ])

    expect(registry.viewer_count).to eq(0)
    expect(source.subscriptions.first.closed).to be(true)
  end

  it "finishes a response body when its maximum duration elapses" do
    user = Factories.user
    repository = Factories.repository(user: user)
    session = RuntimeSession.create!(repository: repository, workspace_ref: "live-duration",
      provider_key: "stub", display_name: "Stub", state: "running")
    viewer = registry.attach(session.id, source)
    ticks = [ 0, 0, RuntimeSessions::LiveStream::MAX_DURATION + 1 ]
    clock = -> { ticks.size > 1 ? ticks.shift : ticks.first }
    body = RuntimeSessions::LiveStream::Body.new(runtime_session_id: session.id, viewer: viewer,
      codec: RuntimeSessions::LiveStream::Codecs.for("mjpeg"), first_frame: nil, clock: clock)

    body.each { |_chunk| nil }

    expect(registry.viewer_count).to eq(0)
    expect(source.subscriptions.first.closed).to be(true)
  end
end
