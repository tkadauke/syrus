require "rails_helper"

RSpec.describe "App API runtime session live stream", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let_it_be(:runtime_session) do
    RuntimeSession.create!(
      repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub",
      display_name: "Stub", state: "running", primary: true, capabilities: { "stream" => "mjpeg" }
    )
  end
  let(:path) { "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{runtime_session.id}/stream" }
  let(:frame) { RuntimeLiveStreamFake.frame(1) }

  before do
    enable_coding_mode!
    register_stub_runtime_provider!
  end

  after { RuntimeSessions::LiveStream.reset! }

  def use_source(source)
    RuntimeSessions::LiveStream.source_resolver = ->(_session) { source }
    source
  end

  def stopping_source(frames)
    session = runtime_session
    use_source(RuntimeLiveStreamFake::Source.new(frames: frames, on_empty: -> { session.update_columns(state: "stopped") }))
  end

  it "requires authentication" do
    stopping_source([ frame ])

    get path

    expect(response).to have_http_status(:unauthorized)
  end

  it "does not serve another user's chat" do
    stopping_source([ frame ])
    sign_in_as(Factories.user)

    get path

    expect(response).to have_http_status(:not_found)
  end

  it "404s when Coding Mode is disabled" do
    allow(Feature).to receive(:coding_mode_enabled?).and_return(false)
    sign_in_as(user)

    get path

    expect(response).to have_http_status(:not_found)
  end

  it "404s when the session has no live media source" do
    sign_in_as(user)

    get path

    expect(response).to have_http_status(:not_found)
    expect(JSON.parse(response.body).dig("error", "code")).to eq("stream_unavailable")
  end

  it "streams JPEG frames as multipart/x-mixed-replace and ends when the session stops" do
    sign_in_as(user)
    stopping_source([ frame, RuntimeLiveStreamFake.frame(2) ])

    get path

    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Type"]).to eq("multipart/x-mixed-replace; boundary=syrusframe")
    expect(response.headers["Cache-Control"]).to include("no-store")
    body = response.body.b
    parts = body.split("--syrusframe\r\n").reject(&:empty?)
    expect(parts.size).to eq(2)
    expect(parts.first).to start_with("Content-Type: image/jpeg\r\nContent-Length: #{RuntimeLiveStreamFake::JPEG.bytesize}\r\n\r\n")
    expect(parts.first).to include(RuntimeLiveStreamFake::JPEG)
    expect(RuntimeSessions::LiveStream.registry.viewer_count).to eq(0)
  end

  it "skips frames that are not JPEG" do
    sign_in_as(user)
    stopping_source([ frame, RuntimeLiveStreamFake.frame(2, bytes: "not a jpeg".b) ])

    get path

    expect(response.body.b.scan("--syrusframe\r\n").size).to eq(1)
  end

  it "answers 415 for a codec the server cannot deliver" do
    sign_in_as(user)
    stopping_source([ RuntimeLiveStreamFake.frame(1, codec: "h264") ])

    get path

    expect(response).to have_http_status(:unsupported_media_type)
    expect(JSON.parse(response.body).dig("error", "code")).to eq("unsupported_codec")
    expect(RuntimeSessions::LiveStream.registry.viewer_count).to eq(0)
  end

  it "answers 503 and releases the viewer when no frame arrives" do
    sign_in_as(user)
    stub_const("RuntimeSessions::LiveStream::FIRST_FRAME_TIMEOUT", 0.05)
    use_source(RuntimeLiveStreamFake::Source.new)

    get path

    expect(response).to have_http_status(:service_unavailable)
    expect(RuntimeSessions::LiveStream.registry.viewer_count).to eq(0)
  end

  it "answers 429 beyond the per-session viewer cap and the global cap" do
    sign_in_as(user)
    source = use_source(RuntimeLiveStreamFake::Source.new(frames: [ frame ]))
    registry = RuntimeSessions::LiveStream.registry
    held = Array.new(RuntimeSessions::LiveStream::MAX_VIEWERS_PER_SESSION) { registry.attach(runtime_session.id, source) }

    get path
    expect(response).to have_http_status(:too_many_requests)
    expect(JSON.parse(response.body).dig("error", "code")).to eq("stream_viewer_limit")

    held.each(&:close)
    stub_const("RuntimeSessions::LiveStream::MAX_VIEWERS_TOTAL", 1)
    other = registry.attach(runtime_session.id + 1000, source)
    get path
    expect(response).to have_http_status(:too_many_requests)
    other.close
    expect(registry.viewer_count).to eq(0)
  end
end
