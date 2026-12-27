require "rails_helper"
require_relative "../simulator/fakes"

# Provider keepalive -> relay handler -> video streamer -> media channel ->
# stream endpoint, with a fake relay and a fake driver. Real idb video and a
# real relay daemon are NOT exercised.
RSpec.describe "iOS simulator live video through the stream endpoint", type: :request do
  include IosSimulatorFakes

  JPEG_FRAME = ("\xFF\xD8".b + "ios-frame".b + "\xFF\xD9".b).freeze

  # A relay whose requests run the real handler in process; frames the handler
  # emits land in `frames`, which the fake media source drains.
  class MediaRelay < IosSimulatorFakes::FakeRelay
    attr_reader :frames

    def initialize(handler)
      super
      @frames = Queue.new
    end

    def call(handler_key, method, params = {}, session: nil, deadline: 30)
      @calls << { handler: handler_key, method: method, params: params, session: session, deadline: deadline }
      context = IosSimulatorFakes::FakeContext.new(session.to_s)
      sink = @frames
      context.define_singleton_method(:emit_media) do |codec:, ts:, key:, data:, seq: nil|
        sink << { "codec" => codec, "ts" => ts, "seq" => seq || 1, "key" => key, "data" => Base64.strict_encode64(data) }
      end
      JSON.parse(JSON.generate(@handler.call(method, JSON.parse(JSON.generate(params)), context)))
    end
  end

  class RelaySubscription
    def initialize(relay, on_drained)
      @relay = relay
      @on_drained = on_drained
    end

    def next_frame(timeout: nil)
      @relay.frames.pop(timeout: [ timeout.to_f, 0.2 ].min) || (@on_drained.call && nil)
    end

    def close = nil
  end

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:udid) { "AAAA-1111" }
  let(:driver) { IosSimulatorFakes::FakeDriver.new(devices: [ IosSimulatorFakes.device(udid, state: "Booted") ]) }
  let(:time) { [ 0.0 ] }
  let(:handler) do
    Ios::Simulator::RelayHandler.new(
      driver: driver, runner: IosSimulatorFakes::FakeRunner.new, thread_factory: IosSimulatorFakes::INLINE_THREADS,
      video_thread_factory: IosSimulatorFakes::INLINE_THREADS, clock: -> { time.first }, sleeper: ->(s) { time[0] += s }
    )
  end
  let(:relay) { MediaRelay.new(handler) }
  let(:runtime_session) do
    RuntimeSession.create!(
      repository: repository, chat_session: chat_session, workspace_ref: "/tmp/ws", provider_key: "ios_simulator",
      display_name: "iOS Simulator", state: "running", primary: true,
      capabilities: Ios::RuntimeSessionProvider.capabilities(repository, {}),
      metadata: { "relay_worker_key" => "mac-1", "simulator_udid" => udid }
    )
  end
  let(:path) { "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{runtime_session.id}/stream" }

  before do
    enable_coding_mode!
    allow(Syrus::Host::RuntimeRelay).to receive(:for_worker).with("mac-1").and_return(relay)
    driver.video_runs = [ [ JPEG_FRAME, -> { time[0] += 0.2 }, JPEG_FRAME ] ]
    sign_in_as(user)
  end

  after { RuntimeSessions::LiveStream.reset! }

  def stream_with_fake_relay
    session = runtime_session
    media_relay = relay
    media_relay.call("ios_simulator", "start_session", { "udid" => udid }, session: session.id)
    media_relay.calls.clear
    RuntimeSessions::LiveStream.source_resolver = lambda do |_|
      source = Object.new
      source.define_singleton_method(:key) { "mac-1:#{session.id}" }
      source.define_singleton_method(:live?) { true }
      source.define_singleton_method(:subscribe) { |capacity:| RelaySubscription.new(media_relay, -> { session.update_columns(state: "stopped") }) }
      source
    end
  end

  it "advertises mjpeg so the panel gets a stream_url while the session is live and none once it stops" do
    RuntimeRelayDaemon.create!(worker_key: "mac-1", connection_id: "c", last_seen_at: Time.current, connected_at: Time.current)

    get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{runtime_session.id}"
    expect(response.parsed_body.dig("capabilities", "stream")).to eq("mjpeg")
    expect(response.parsed_body["stream_url"]).to eq(path)

    runtime_session.update!(state: "stopped")
    get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{runtime_session.id}"
    expect(response.parsed_body["stream_url"]).to be_nil
  end

  it "starts the worker's video lazily when a viewer attaches and serves its JPEG frames as multipart MJPEG" do
    stream_with_fake_relay
    expect(relay.calls).to be_empty

    get path

    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Type"]).to eq("multipart/x-mixed-replace; boundary=syrusframe")
    expect(relay.calls.map { |c| c[:method] }).to include("watch_video")
    expect(relay.calls.first).to include(handler: "ios_simulator", session: runtime_session.id)
    parts = response.body.b.split("--syrusframe\r\n").reject(&:empty?)
    expect(parts.size).to eq(2)
    expect(parts).to all(include(JPEG_FRAME))
    expect(driver.video_calls.first).to include(codec: :mjpeg)
    expect(RuntimeSessions::LiveStream.registry.viewer_count).to eq(0)
  end
end
