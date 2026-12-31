require "rails_helper"
require_relative "../support/terminal_fixtures"
require "socket"
require "timeout"
require "base64"

RSpec.describe Terminal::Relay, :ci_only do
  include TerminalFixtures
  HANG_GUARD = 60

  class FakePtyInput
    attr_reader :winsize, :sizes

    def initialize(io)
      @io = io
      @sizes = Queue.new
    end

    def write(data)
      @io.write(data)
    end

    def winsize=(value)
      @winsize = value
      @sizes << value
    end

    def close
      @io.close unless @io.closed?
    end

    def closed?
      @io.closed?
    end
  end

  let(:user) { Factories.user }
  let(:session) { terminal_session(auth_token: "token-123") }
  let(:pid) { 987_654_321 }
  let(:ready) { Queue.new }
  let(:pipes) { [] }

  def build_relay
    pty_out_read, child_output_write = IO.pipe
    pty_input_read, pty_input_write = IO.pipe
    pty_in = FakePtyInput.new(pty_input_write)
    relay = described_class.new(session: session, command: [ "bash" ], env: { "TERM" => "xterm" })

    pipes.push(pty_out_read, child_output_write, pty_input_read, pty_input_write)
    allow(PTY).to receive(:spawn) do |&block|
      ready << :started
      block.call(pty_out_read, pty_in, pid)
    end

    [ relay, child_output_write, pty_input_read, pty_in ]
  end

  def run_relay(relay)
    thread = Thread.new { relay.run }
    thread[:terminal_relay_spec] = true
    expect(ready.pop(timeout: HANG_GUARD)).to eq(:started), "relay did not reach PTY startup"
    expect(session.reload).to be_relay_ready
    thread
  end

  def await_exit(thread)
    expect(thread.join(HANG_GUARD)).to eq(thread), "relay did not exit"
  end

  def simulate_child(&alive)
    allow(Process).to receive(:waitpid).and_call_original
    allow(Process).to receive(:waitpid).with(pid, Process::WNOHANG) { alive.call ? nil : pid }
  end

  def connect_and_auth(token = session.auth_token)
    host, port = session.reload.relay_address.split(":")
    socket = TCPSocket.new(host, port.to_i)
    socket.write({ token: token }.to_json)
    socket.write("\n")
    socket
  end

  def read_available(io)
    Timeout.timeout(HANG_GUARD, Timeout::Error, "PTY did not receive input") { io.readpartial(16 * 1024) }
  end

  def read_json_frame(io)
    line = Timeout.timeout(HANG_GUARD, Timeout::Error, "relay did not send a frame") { io.gets }
    JSON.parse(line)
  end

  def sync_input(socket, input)
    socket.puts({ type: "input", data: "ready" }.to_json)
    expect(read_available(input)).to eq("ready")
  end

  def relay_for_host
    described_class.new(session: session, command: [ "bash" ], env: {})
  end

  def with_terminal_host(value)
    previous = ENV["SYRUS_TERMINAL_HOST"]
    value.nil? ? ENV.delete("SYRUS_TERMINAL_HOST") : ENV["SYRUS_TERMINAL_HOST"] = value
    yield
  ensure
    previous.nil? ? ENV.delete("SYRUS_TERMINAL_HOST") : ENV["SYRUS_TERMINAL_HOST"] = previous
  end

  after do
    Thread.list.each do |thread|
      next if thread == Thread.current
      next unless thread[:terminal_relay_spec]

      thread.kill
      await_exit(thread)
    end
    pipes.each(&:close)
  end

  it "accepts the auth token and relays output as JSON frames" do
    relay, child_output_write, pty_input_read, = build_relay
    thread = run_relay(relay)
    socket = connect_and_auth

    # Wait for live input before testing live output.
    socket.write({ type: "input", data: "from tcp" }.to_json)
    socket.write("\n")
    expect(read_available(pty_input_read)).to eq("from tcp")

    child_output_write.write("from pty")
    frame = read_json_frame(socket)
    expect(frame["type"]).to eq("output")
    expect(Base64.decode64(frame["data"])).to eq("from pty")

    socket.close
    await_exit(thread)
    expect(session.reload).to be_finished
    expect(session.outcome).to eq("exited")
  ensure
    socket&.close unless socket&.closed?
    child_output_write&.close unless child_output_write&.closed?
    pty_input_read&.close unless pty_input_read&.closed?
  end

  it "rejects an invalid auth token and closes the connection" do
    relay, child_output_write, pty_input_read, = build_relay
    thread = run_relay(relay)
    socket = connect_and_auth("wrong-token")

    expect { Timeout.timeout(HANG_GUARD, Timeout::Error, "invalid client remained connected") { socket.readpartial(1) } }.to raise_error(EOFError)
    await_exit(thread)
    expect(session.reload).to be_finished
  ensure
    socket&.close unless socket&.closed?
    child_output_write&.close unless child_output_write&.closed?
    pty_input_read&.close unless pty_input_read&.closed?
  end

  it "allows a second client to reconnect after the first disconnects" do
    relay, child_output_write, pty_input_read, = build_relay
    pty_alive = true
    idle_polls = Queue.new
    simulate_child do
      idle_polls << :idle
      pty_alive
    end
    thread = run_relay(relay)
    first_socket = connect_and_auth

    sync_input(first_socket, pty_input_read)
    # Discard any poll from before authentication. The next child check
    # confirms the relay has observed an empty client list.
    idle_polls.clear
    first_socket.close
    expect(idle_polls.pop(timeout: HANG_GUARD)).to eq(:idle), "relay never observed the first client's disconnect"
    second_socket = connect_and_auth

    expect(session.reload).to be_running

    second_socket.write({ type: "input", data: "from second client" }.to_json)
    second_socket.write("\n")
    expect(read_available(pty_input_read)).to eq("from second client")

    child_output_write.write("after reconnect")
    frame = read_json_frame(second_socket)
    expect(frame["type"]).to eq("output")
    expect(Base64.decode64(frame["data"])).to eq("after reconnect")

    pty_alive = false
    second_socket.close
    await_exit(thread)
    expect(session.reload).to be_finished
    expect(session.outcome).to eq("exited")
  ensure
    first_socket&.close unless first_socket&.closed?
    second_socket&.close unless second_socket&.closed?
    child_output_write&.close unless child_output_write&.closed?
    pty_input_read&.close unless pty_input_read&.closed?
  end

  it "finalizes the session when the reconnect timeout expires" do
    relay, child_output_write, pty_input_read, = build_relay
    simulate_child { true }
    thread = run_relay(relay)
    socket = connect_and_auth

    sync_input(socket, pty_input_read)
    stub_const("#{described_class}::RECONNECT_TIMEOUT", 0)
    socket.close

    await_exit(thread)
    expect(thread).not_to be_alive
    expect(session.reload).to be_finished
    expect(session.outcome).to eq("exited")
  ensure
    socket&.close unless socket&.closed?
    child_output_write&.close unless child_output_write&.closed?
    pty_input_read&.close unless pty_input_read&.closed?
  end

  it "finalizes immediately when the PTY exits between connections" do
    relay, child_output_write, pty_input_read, = build_relay
    stub_const("#{described_class}::RECONNECT_TIMEOUT", HANG_GUARD * 2)
    simulate_child { false }
    thread = run_relay(relay)
    socket = connect_and_auth
    sync_input(socket, pty_input_read)

    socket.close

    await_exit(thread)
    expect(thread).not_to be_alive
    expect(session.reload).to be_finished
    expect(session.outcome).to eq("exited")
  ensure
    socket&.close unless socket&.closed?
    child_output_write&.close unless child_output_write&.closed?
    pty_input_read&.close unless pty_input_read&.closed?
  end

  it "applies resize frames without forwarding them to the PTY input" do
    relay, child_output_write, pty_input_read, pty_in = build_relay
    thread = run_relay(relay)
    socket = connect_and_auth

    socket.write({ type: "resize", cols: 220, rows: 50 }.to_json)
    socket.write("\n")

    sync_input(socket, pty_input_read)
    expect(pty_in.winsize).to eq([ 50, 220 ])

    socket.close
    await_exit(thread)
  ensure
    socket&.close unless socket&.closed?
    child_output_write&.close unless child_output_write&.closed?
    pty_input_read&.close unless pty_input_read&.closed?
  end

  it "polls finished_at, terminates the PTY pid, and finalizes the session" do
    stub_const("#{described_class}::KILL_POLL_INTERVAL_SECONDS", 0.05)
    relay, child_output_write, pty_input_read, = build_relay
    signals = Queue.new
    allow(Process).to receive(:kill).and_call_original
    allow(Process).to receive(:kill).with("TERM", pid) { signals << :term }

    thread = run_relay(relay)
    socket = connect_and_auth
    sync_input(socket, pty_input_read)
    Terminal::KillSession.call(Terminal::Session.find(session.id))

    expect(signals.pop(timeout: HANG_GUARD)).to eq(:term), "relay did not terminate the PTY"
    await_exit(thread)
    expect(session.reload).to be_finished
    expect(session.outcome).to eq("killed")
  ensure
    socket&.close unless socket&.closed?
    child_output_write&.close unless child_output_write&.closed?
    pty_input_read&.close unless pty_input_read&.closed?
  end

  it "broadcasts PTY output to all simultaneous clients" do
    relay, child_output_write, pty_input_read, = build_relay
    pty_alive = true
    simulate_child { pty_alive }
    thread = run_relay(relay)
    socket1 = connect_and_auth
    socket2 = connect_and_auth

    # Both clients must be live before the broadcast.
    sync_input(socket1, pty_input_read)
    sync_input(socket2, pty_input_read)

    child_output_write.write("broadcast")
    frame1 = read_json_frame(socket1)
    frame2 = read_json_frame(socket2)

    expect(frame1["type"]).to eq("output")
    expect(Base64.decode64(frame1["data"])).to eq("broadcast")
    expect(frame2["type"]).to eq("output")
    expect(Base64.decode64(frame2["data"])).to eq("broadcast")

    pty_alive = false
    socket1.close
    socket2.close
    await_exit(thread)
  ensure
    socket1&.close unless socket1&.closed?
    socket2&.close unless socket2&.closed?
    child_output_write&.close unless child_output_write&.closed?
    pty_input_read&.close unless pty_input_read&.closed?
  end

  it "truncates the scrollback on a UTF-8 boundary so no multibyte char is split" do
    stub_const("#{described_class}::SCROLLBACK_SIZE", 64)
    relay, output, input, = build_relay
    thread = run_relay(relay)
    first = connect_and_auth
    sync_input(first, input)
    # The excess three bytes end inside the euro sign.
    suffix = "a" * (described_class::SCROLLBACK_SIZE - 1)
    output.write("a€" + suffix)
    expect(read_json_frame(first)["type"]).to eq("output")

    late = connect_and_auth
    frame = read_json_frame(late)
    expect(frame["type"]).to eq("replay")
    scrollback = Base64.strict_decode64(frame.fetch("data")).force_encoding("UTF-8")
    expect(scrollback).to be_valid_encoding
    expect(scrollback).to eq(suffix)
    output.close
    await_exit(thread)
  ensure
    first&.close
    late&.close
  end

  it "exports a conservative TERM by default for PTY child processes" do
    relay = described_class.new(session: session, command: [ "bash" ], env: {})

    allow(PTY).to receive(:spawn)
    relay.run

    expect(PTY).to have_received(:spawn).with(
      hash_including("TERM" => "dumb"),
      "bash",
      hash_including(chdir: session.working_directory)
    )
  end

  it "allows callers to override the default PTY TERM" do
    relay = described_class.new(
      session: session,
      command: [ "bash" ],
      env: { "TERM" => "xterm-256color", "VISIBLE" => "yes" }
    )

    allow(PTY).to receive(:spawn)
    relay.run

    expect(PTY).to have_received(:spawn).with(
      hash_including("TERM" => "xterm-256color", "VISIBLE" => "yes"),
      "bash",
      hash_including(chdir: session.working_directory)
    )
  end

  it "sends the scrollback buffer as a replay frame to a late-joining client" do
    relay, child_output_write, input, = build_relay
    pty_alive = true
    simulate_child { pty_alive }
    thread = run_relay(relay)
    socket1 = connect_and_auth

    sync_input(socket1, input)
    child_output_write.write("scrollback data")
    read_json_frame(socket1)  # Drain socket1 so scrollback is appended

    socket2 = connect_and_auth
    replay = read_json_frame(socket2)

    expect(replay["type"]).to eq("replay")
    expect(Base64.decode64(replay["data"])).to eq("scrollback data")

    pty_alive = false
    socket1.close
    socket2.close
    await_exit(thread)
  ensure
    socket1&.close unless socket1&.closed?
    socket2&.close unless socket2&.closed?
    child_output_write&.close unless child_output_write&.closed?
  end

  it "routes input from any connected client to the PTY" do
    relay, _, pty_input_read, = build_relay
    pty_alive = true
    simulate_child { pty_alive }
    thread = run_relay(relay)
    socket1 = connect_and_auth
    socket2 = connect_and_auth

    socket1.write({ type: "input", data: "from socket1" }.to_json)
    socket1.write("\n")
    expect(read_available(pty_input_read)).to eq("from socket1")

    socket2.write({ type: "input", data: "from socket2" }.to_json)
    socket2.write("\n")
    expect(read_available(pty_input_read)).to eq("from socket2")

    pty_alive = false
    socket1.close
    socket2.close
    await_exit(thread)
  ensure
    socket1&.close unless socket1&.closed?
    socket2&.close unless socket2&.closed?
    pty_input_read&.close unless pty_input_read&.closed?
  end

  it "applies the minimum of all connected clients' sizes when resizing" do
    relay, _, input, pty_in = build_relay
    pty_alive = true
    simulate_child { pty_alive }
    thread = run_relay(relay)
    socket1 = connect_and_auth
    socket2 = connect_and_auth

    socket1.write({ type: "resize", cols: 100, rows: 30 }.to_json)
    socket1.write("\n")
    sync_input(socket1, input)
    expect(pty_in.winsize).to eq([ 30, 100 ])

    socket2.write({ type: "resize", cols: 80, rows: 24 }.to_json)
    socket2.write("\n")
    sync_input(socket2, input)
    expect(pty_in.winsize).to eq([ 24, 80 ])

    pty_alive = false
    socket1.close
    socket2.close
    await_exit(thread)
  ensure
    socket1&.close unless socket1&.closed?
    socket2&.close unless socket2&.closed?
  end

  it "recomputes minimum terminal size when a client disconnects" do
    relay, child_output_write, input, pty_in = build_relay
    pty_alive = true
    simulate_child { pty_alive }
    thread = run_relay(relay)
    socket1 = connect_and_auth
    socket2 = connect_and_auth

    socket1.write({ type: "resize", cols: 80, rows: 24 }.to_json)
    socket1.write("\n")
    sync_input(socket1, input)
    socket2.write({ type: "resize", cols: 100, rows: 30 }.to_json)
    socket2.write("\n")
    sync_input(socket2, input)

    expect(pty_in.winsize).to eq([ 24, 80 ])
    pty_in.sizes.clear
    socket1.close
    expect(pty_in.sizes.pop(timeout: HANG_GUARD)).to eq([ 30, 100 ])
    expect(pty_in.winsize).to eq([ 30, 100 ])

    child_output_write.write("after disconnect")
    frame = read_json_frame(socket2)
    expect(frame["type"]).to eq("output")
    expect(Base64.decode64(frame["data"])).to eq("after disconnect")

    pty_alive = false
    socket2.close
    await_exit(thread)
    expect(session.reload).to be_finished
  ensure
    socket1&.close unless socket1&.closed?
    socket2&.close unless socket2&.closed?
    child_output_write&.close unless child_output_write&.closed?
  end

  it "waits for all clients to disconnect before applying the reconnect timeout" do
    relay, _, input, pty_in = build_relay
    simulate_child { true }
    thread = run_relay(relay)
    socket1 = connect_and_auth
    socket2 = connect_and_auth

    socket1.puts({ type: "resize", cols: 60, rows: 20 }.to_json)
    sync_input(socket1, input)
    socket2.puts({ type: "resize", cols: 80, rows: 24 }.to_json)
    sync_input(socket2, input)
    expect(pty_in.winsize).to eq([ 20, 60 ])
    pty_in.sizes.clear
    stub_const("#{described_class}::RECONNECT_TIMEOUT", 0)
    socket1.close
    # Recomputing the remaining client's size confirms the disconnect was processed.
    expect(pty_in.sizes.pop(timeout: HANG_GUARD)).to eq([ 24, 80 ])
    sync_input(socket2, input)
    expect(thread).to be_alive

    socket2.close
    await_exit(thread)
    expect(thread).not_to be_alive
    expect(session.reload).to be_finished
    expect(session.outcome).to eq("exited")
  ensure
    socket1&.close unless socket1&.closed?
    socket2&.close unless socket2&.closed?
  end

  it "uses SYRUS_TERMINAL_HOST when set" do
    with_terminal_host("worker") do
      expect(relay_for_host.relay_host).to eq("worker")
    end
  end

  it "falls back to localhost when SYRUS_TERMINAL_HOST is not set" do
    with_terminal_host(nil) do
      expect(relay_for_host.relay_host).to eq("127.0.0.1")
    end
  end

  it "falls back to localhost when SYRUS_TERMINAL_HOST is blank" do
    with_terminal_host("") do
      expect(relay_for_host.relay_host).to eq("127.0.0.1")
    end
  end
end
