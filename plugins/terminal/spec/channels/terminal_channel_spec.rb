require "rails_helper"
require_relative "../support/terminal_fixtures"

RSpec.describe TerminalChannel, type: :channel do
  include TerminalFixtures
  let(:user) { Factories.user }
  let(:relay_address) { "127.0.0.1:4444" }
  let(:pair) { Socket.pair(:UNIX, :STREAM, 0) }
  let(:socket) { pair.first }
  let(:peer) { pair.last }

  after do
    unsubscribe if subscription&.confirmed? && !socket.closed?
    pair.each(&:close)
  end

  def connected_session(**attrs)
    terminal_session(relay_address: relay_address, **attrs)
  end

  before do
    stub_connection current_user: user
  end

  def enable_terminal
    PluginRecord.find_or_create_by!(name: "terminal").update!(enabled: true, disableable: true)
  end

  def connect(session)
    allow(Socket).to receive(:tcp).and_call_original
    allow(Socket).to receive(:tcp).with("127.0.0.1", 4444, any_args).and_return(socket)
    subscribe(session_id: session.id)
    expect(subscription).to be_confirmed
    read_frame
  end

  def read_frame
    line = Timeout.timeout(60, Timeout::Error, "channel did not send a relay frame") { peer.gets }
    expect(line).to end_with("\n")
    JSON.parse(line)
  end

  it "rejects subscriptions when the terminal feature is disabled" do
    session = connected_session

    subscribe(session_id: session.id)

    expect(subscription).to be_rejected
  end

  it "rejects subscriptions for missing sessions" do
    enable_terminal

    subscribe(session_id: 12_345)

    expect(subscription).to be_rejected
  end

  it "rejects subscriptions for sessions owned by another user" do
    enable_terminal
    session = connected_session(user: Factories.user)

    subscribe(session_id: session.id)

    expect(subscription).to be_rejected
  end

  it "rejects subscriptions for finished sessions" do
    enable_terminal
    session = connected_session(finished_at: Time.current, outcome: "exited")

    subscribe(session_id: session.id)

    expect(subscription).to be_rejected
  end

  it "polls until the relay address is ready before connecting" do
    enable_terminal
    session = connected_session(relay_address: nil)

    publish = lambda do |event|
      session.update!(relay_address: relay_address) if event.payload[:class_name] == Terminal::Session.name && !session.relay_ready?
    end
    ActiveSupport::Notifications.subscribed(publish, "instantiation.active_record") do
      expect(connect(session)).to include("token" => session.auth_token)
    end
  end

  it "rejects when the relay address is not ready before the timeout" do
    enable_terminal
    session = connected_session(relay_address: nil)
    stub_const("#{described_class}::RELAY_ADDRESS_TIMEOUT", 0.seconds)

    subscribe(session_id: session.id)

    expect(subscription).to be_rejected
  end

  it "sends the auth token to the relay after connecting" do
    enable_terminal
    session = connected_session

    expect(connect(session)).to include("token" => session.auth_token)
  end

  it "forwards browser messages as newline-delimited JSON frames" do
    enable_terminal
    session = connected_session
    connect(session)

    perform :receive, { "type" => "input", "data" => "ls\n" }
    perform :receive, { "type" => "resize", "cols" => 120, "rows" => 40 }

    expect(read_frame).to eq({ "type" => "input", "data" => "ls\n" })
    expect(read_frame).to eq({ "type" => "resize", "cols" => 120, "rows" => 40 })
  end

  it "transmits a disconnect frame when forwarding to the relay fails" do
    enable_terminal
    session = connected_session
    connect(session)
    peer.close_read

    perform :receive, { "type" => "input", "data" => "ls\n" }

    expect(transmissions).to include({ "type" => "disconnected" })
  end

  it "forwards output frames from the relay to the browser" do
    enable_terminal
    session = connected_session
    forward_frame(session, "output", "hello\x00".b)
  end

  it "forwards replay frames from the relay to the browser" do
    enable_terminal
    forward_frame(connected_session, "replay", "scrollback".b)
  end

  def forward_frame(session, type, data)
    connect(session)
    frame = { "type" => type, "data" => Base64.strict_encode64(data) }
    peer.puts(frame.to_json)
    peer.close_write

    Timeout.timeout(60, Timeout::Error, "channel did not report relay EOF") do
      Thread.pass until transmissions.include?({ "type" => "disconnected" })
    end
    expect(transmissions).to include(frame, { "type" => "disconnected" })
  end

  it "closes the relay socket and kills the reader thread when unsubscribed" do
    enable_terminal
    readers = Queue.new
    allow(socket).to receive(:read_nonblock).and_wrap_original do |read, *args|
      readers << Thread.current
      read.call(*args)
    end
    connect(connected_session)
    reader = readers.pop(timeout: 60)
    expect(reader).to be_a(Thread)

    unsubscribe

    expect(socket).to be_closed
    expect(reader.join(60)).to eq(reader)
  end
end
