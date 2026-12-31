require "rails_helper"

RSpec.describe RuntimeTerminal::RelayClient do
  let_it_be(:user) { Factories.user }

  def terminal_session(relay_address: nil)
    Terminal::Session.create!(
      user: user,
      workflow: nil,
      name: "Runtime Terminal",
      working_directory: "/workspace/chat-1",
      relay_address: relay_address,
      started_at: 1.minute.ago
    )
  end

  describe "#initialize" do
    it "raises ConnectionError when the terminal session has no relay address yet" do
      session = terminal_session(relay_address: nil)

      expect { described_class.new(session) }.to raise_error(described_class::ConnectionError)
    end

    it "raises ConnectionError when the relay address does not parse as host:port" do
      session = terminal_session(relay_address: "not-a-valid-address")

      expect { described_class.new(session) }.to raise_error(described_class::ConnectionError)
    end

    it "raises ConnectionError when nothing is listening at the relay address" do
      session = terminal_session(relay_address: "127.0.0.1:1")

      expect { described_class.new(session) }.to raise_error(described_class::ConnectionError)
    end

    it "bounds relay connection setup" do
      session = terminal_session(relay_address: "127.0.0.1:1234")
      allow(Socket).to receive(:tcp).and_call_original
      expect(Socket).to receive(:tcp)
        .with("127.0.0.1", 1234, hash_including(connect_timeout: described_class::CONNECT_TIMEOUT_SECONDS))
        .and_raise(Errno::ETIMEDOUT)

      expect { described_class.new(session) }.to raise_error(described_class::ConnectionError)
    end

    it "authenticates with the terminal session's auth token and drains the initial replay" do
      relay = RuntimeTerminalFakeRelay.new(replay: "welcome\n")
      session = terminal_session(relay_address: relay.address)

      client = described_class.new(session)

      expect(relay.auth_payload).to eq("token" => session.auth_token)
      expect(client.inspect_scrollback).to eq("welcome\n")
    ensure
      client&.close
      relay&.stop
    end
  end

  describe "#inspect_scrollback" do
    it "accumulates output frames received after connecting" do
      relay = RuntimeTerminalFakeRelay.new(replay: "boot\n")
      session = terminal_session(relay_address: relay.address)
      client = described_class.new(session)

      relay.write_output("more output")

      expect(client.inspect_scrollback).to eq("boot\nmore output")
    ensure
      client&.close
      relay&.stop
    end
  end

  describe "#inspect_screen" do
    it "applies replay and subsequent output to one authoritative screen" do
      relay = RuntimeTerminalFakeRelay.new(replay: "old\rNEW")
      session = terminal_session(relay_address: relay.address)
      client = described_class.new(session)
      relay.write_output("\e[2;1H\e[38;2;10;20;30mcolor")

      snapshot = client.inspect_screen

      expect(snapshot).to include(kind: "terminal_screen", generation: 2, cols: 80, rows: 24)
      expect(snapshot.fetch(:lines).first).to eq("NEW")
      expect(snapshot.fetch(:lines).second).to eq("color")
    ensure
      client&.close
      relay&.stop
    end

    it "continues generation from a replaced relay client" do
      relay = RuntimeTerminalFakeRelay.new(replay: "restored")
      session = terminal_session(relay_address: relay.address)
      client = described_class.new(session, generation: 7)

      expect(client.inspect_screen.fetch(:generation)).to eq(8)
    ensure
      client&.close
      relay&.stop
    end

    it "bounds retained raw output" do
      stub_const("RuntimeTerminal::RelayClient::MAX_SCROLLBACK_BYTES", 8)
      relay = RuntimeTerminalFakeRelay.new(replay: "0123456789")
      client = described_class.new(terminal_session(relay_address: relay.address))

      expect(client.inspect_scrollback).to eq("23456789")
    ensure
      client&.close
      relay&.stop
    end

    it "raises a connection error after close while preserving its generation" do
      relay = RuntimeTerminalFakeRelay.new(replay: "ready")
      client = described_class.new(terminal_session(relay_address: relay.address))
      generation = client.screen_generation

      client.close

      expect { client.inspect_screen }.to raise_error(described_class::ConnectionError)
      expect(client.screen_generation).to eq(generation)
    ensure
      client&.close
      relay&.stop
    end
  end


  describe "screen synchronization" do
    it "waits for a later generation and visible text without sleeping" do
      relay = RuntimeTerminalFakeRelay.new(replay: "prompt")
      client = described_class.new(terminal_session(relay_address: relay.address))
      generation = client.screen_generation
      writer = Thread.new { relay.write_output(" ready") }

      result = client.inspect_screen(after_generation: generation, wait_for_text: "ready", timeout_seconds: described_class::MAX_WAIT_SECONDS)

      expect(result).to include(settled: true, generation: generation + 1)
      expect(result.fetch(:lines).first).to eq("prompt ready")
      writer.join
    ensure
      writer&.join
      client&.close
      relay&.stop
    end

    it "returns the latest screen with settled false at the bounded timeout" do
      relay = RuntimeTerminalFakeRelay.new(replay: "prompt")
      client = described_class.new(terminal_session(relay_address: relay.address))

      result = client.inspect_screen(wait_for_text: "missing", timeout_seconds: 0.01)

      expect(result).to include(settled: false)
    ensure
      client&.close
      relay&.stop
    end

    it "keeps concurrent input and inspection within their own timeout budgets" do
      relay = RuntimeTerminalFakeRelay.new(replay: "prompt")
      client = described_class.new(terminal_session(relay_address: relay.address))
      waiting = Queue.new
      allow(IO).to receive(:select).and_wrap_original do |original, *args|
        waiting << true if Thread.current[:waiting_for_prompt] && waiting.empty?
        original.call(*args)
      end
      long_wait = Thread.new do
        Thread.current[:waiting_for_prompt] = true
        client.inspect_screen(wait_for_text: "finished", timeout_seconds: described_class::MAX_WAIT_SECONDS)
      end
      expect(waiting.pop(timeout: 60)).to be(true), "inspection never began waiting for output"

      expect(client.input(type: "stdin", data: "x")).to be(true)
      result = client.inspect_screen(wait_for_text: "also missing", timeout_seconds: 0.02)
      expect(long_wait).to be_alive
      expect(result).to include(settled: false)
      relay.write_output(" finished")
      expect(long_wait.value).to include(settled: true)
    ensure
      long_wait&.kill&.join
      client&.close
      relay&.stop
    end

    it "returns compact styled runs only when requested" do
      relay = RuntimeTerminalFakeRelay.new(replay: "\e[31mred\e[0m plain")
      client = described_class.new(terminal_session(relay_address: relay.address))

      plain = client.inspect_screen
      styled = client.inspect_screen(include_styles: true)

      expect(plain).not_to have_key(:styled_runs)
      expect(styled.fetch(:styled_runs).first).to include(
        include(text: "red", foreground: { mode: "ansi", value: 1 }),
        include(text: " plain", foreground: nil)
      )
    ensure
      client&.close
      relay&.stop
    end
  end

  describe "#closed?" do
    it "is false for a freshly connected client" do
      relay = RuntimeTerminalFakeRelay.new
      session = terminal_session(relay_address: relay.address)
      client = described_class.new(session)

      expect(client.closed?).to be false
    ensure
      client&.close
      relay&.stop
    end

    it "is true after #close" do
      relay = RuntimeTerminalFakeRelay.new
      session = terminal_session(relay_address: relay.address)
      client = described_class.new(session)

      client.close

      expect(client.closed?).to be true
    ensure
      relay&.stop
    end
  end

  describe "#input" do
    let(:relay) { RuntimeTerminalFakeRelay.new }
    let(:session) { terminal_session(relay_address: relay.address) }
    let(:client) { described_class.new(session) }

    after do
      client.close
      relay.stop
    end

    it "sends stdin data verbatim" do
      client.input(type: "stdin", data: "whoami\n")

      expect(relay.next_control).to eq("type" => "input", "data" => "whoami\n")
    end

    it "sends literal keyboard text when data/text is present" do
      client.input(type: "keyboard", text: "hello")

      expect(relay.next_control).to eq("type" => "input", "data" => "hello")
    end

    it "rejects input payloads above the bounded maximum" do
      oversized = "x" * (described_class::MAX_INPUT_BYTES + 1)

      expect { client.input(type: "stdin", data: oversized) }
        .to raise_error(described_class::UnsupportedInput)
      client.input(type: "stdin", data: "sentinel")
      expect(relay.next_control(timeout: 60)).to eq("type" => "input", "data" => "sentinel")
    end

    it "maps named keys to their terminal escape sequences" do
      {
        "Enter" => "\r",
        "Tab" => "\t",
        "Backspace" => "\x7f",
        "Escape" => "\e",
        "ArrowUp" => "\e[A",
        "ArrowDown" => "\e[B",
        "Delete" => "\e[3~",
        "Home" => "\e[H",
        "End" => "\e[F",
        "PageUp" => "\e[5~",
        "PageDown" => "\e[6~",
        "Shift+Tab" => "\e[Z",
        "F1" => "\eOP",
        "F4" => "\eOS",
        "F5" => "\e[15~",
        "F12" => "\e[24~"
      }.each do |key, sequence|
        client.input(type: "key", key: key)

        expect(relay.next_control).to eq("type" => "input", "data" => sequence)
      end
    end

    it "maps Ctrl chords and structured modifiers to control bytes" do
      [
        [ { type: "key", key: "Ctrl+C" }, "\x03" ],
        [ { type: "key", key: "d", modifiers: [ "ctrl" ] }, "\x04" ],
        [ { type: "key", key: "L", ctrl: true }, "\x0c" ],
        [ { type: "key", key: "Tab", shift: true }, "\e[Z" ],
        [ { type: "key", key: "Ctrl+[" }, "\e" ],
        [ { type: "key", key: "Ctrl+Space" }, "\x00" ]
      ].each do |event, sequence|
        client.input(event)

        expect(relay.next_control).to eq("type" => "input", "data" => sequence)
      end
    end

    it "raises UnsupportedInput for an unsupported Ctrl chord" do
      expect { client.input(type: "key", key: "Ctrl+F1") }
        .to raise_error(described_class::UnsupportedInput)
    end

    it "rejects modifiers that would otherwise be silently discarded" do
      [
        { type: "key", key: "Alt+Enter" },
        { type: "key", key: "F1", modifiers: [ "meta" ] },
        { type: "key", key: "ArrowUp", shift: true }
      ].each do |event|
        expect { client.input(event) }
          .to raise_error(described_class::UnsupportedInput)
      end
    end

    it "raises UnsupportedInput for an unrecognized key with no text/data" do
      expect { client.input(type: "keyboard", key: "F13") }.to raise_error(described_class::UnsupportedInput)
    end

    it "sends a resize frame for positive cols/rows" do
      client.input(type: "resize", cols: 120, rows: 40)

      expect(relay.next_control).to eq("type" => "resize", "cols" => 120, "rows" => 40)
      expect(client.inspect_screen).to include(cols: 120, rows: 40, generation: 1)
    end

    it "accepts 'columns' as an alias for cols" do
      client.input(type: "resize", columns: 80, rows: 24)

      expect(relay.next_control).to eq("type" => "resize", "cols" => 80, "rows" => 24)
    end

    def connected_socket
      socket = nil
      allow(Socket).to receive(:tcp).and_wrap_original do |original, *args, **options|
        socket = original.call(*args, **options)
      end
      client
      socket
    end

    it "does not resize the emulator when the relay write fails" do
      screen = RuntimeTerminal::Screen.new
      allow(RuntimeTerminal::Screen).to receive(:new).and_return(screen)
      socket = connected_socket
      allow(socket).to receive(:write_nonblock).and_raise(Errno::EPIPE)

      expect { client.input(type: "resize", cols: 120, rows: 40) }
        .to raise_error(described_class::ConnectionError)
      expect(screen.snapshot).to include(cols: 80, rows: 24, generation: 0)
    end

    it "bounds a stalled relay write" do
      socket = connected_socket
      allow(socket).to receive(:write_nonblock).and_return(:wait_writable)
      allow(IO).to receive(:select).and_call_original
      allow(IO).to receive(:select).with(nil, [ socket ], nil, a_value_between(0, described_class::WRITE_TIMEOUT_SECONDS)).and_return(nil)

      expect { client.input(type: "stdin", data: "x") }
        .to raise_error(described_class::ConnectionError)
      expect(client.closed?).to be(true)
    end

    it "raises UnsupportedInput for non-positive resize dimensions" do
      expect { client.input(type: "resize", cols: 0, rows: 24) }.to raise_error(described_class::UnsupportedInput)
    end

    it "rejects resize dimensions above the bounded screen maximum" do
      expect { client.input(type: "resize", cols: described_class::MAX_COLS + 1, rows: 24) }
        .to raise_error(described_class::UnsupportedInput)
      expect { client.input(type: "resize", cols: 80, rows: described_class::MAX_ROWS + 1) }
        .to raise_error(described_class::UnsupportedInput)
    end

    it "raises UnsupportedInput when resize is missing rows entirely" do
      expect { client.input(type: "resize", cols: 80) }.to raise_error(described_class::UnsupportedInput)
    end

    it "sends a press-then-release pair for a click" do
      client.input(type: "pointer", action: "click", x: 5, y: 10, button: "left")

      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<0;5;10M")
      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<3;5;10m")
    end

    it "sends only a press frame for mousedown" do
      client.input(type: "pointer", action: "mousedown", x: 3, y: 4, button: "right")

      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<2;3;4M")
    end

    it "sends only a release frame for mouseup" do
      client.input(type: "pointer", action: "mouseup", x: 3, y: 4)

      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<3;3;4m")
    end

    it "sends a drag frame (button code + 32) for mousemove" do
      client.input(type: "pointer", action: "mousemove", x: 7, y: 8, button: "middle")

      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<33;7;8M")
    end

    it "sends the wheel-up sequence for wheel_up" do
      client.input(type: "pointer", action: "wheel_up", x: 1, y: 1)

      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<64;1;1M")
    end

    it "sends the wheel-down sequence for wheel_down" do
      client.input(type: "pointer", action: "wheel_down", x: 1, y: 1)

      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<65;1;1M")
    end

    it "resolves a generic wheel event's direction from delta_y" do
      client.input(type: "wheel", x: 1, y: 1, delta_y: 3)

      expect(relay.next_control).to eq("type" => "input", "data" => "\e[<65;1;1M")
    end

    it "raises UnsupportedInput for a pointer event with non-positive coordinates" do
      expect { client.input(type: "pointer", action: "click", x: 0, y: 5) }
        .to raise_error(described_class::UnsupportedInput)
    end

    it "raises UnsupportedInput for an unrecognized pointer action" do
      expect { client.input(type: "pointer", action: "doubleclick", x: 1, y: 1) }
        .to raise_error(described_class::UnsupportedInput)
    end

    it "raises UnsupportedInput for an unrecognized button name" do
      expect { client.input(type: "pointer", action: "click", x: 1, y: 1, button: "stylus") }
        .to raise_error(described_class::UnsupportedInput)
    end

    it "raises UnsupportedInput for a completely unrecognized event type" do
      expect { client.input(type: "touch", x: 1, y: 1) }.to raise_error(described_class::UnsupportedInput)
    end

    it "raises ConnectionError when writing to an already-closed client" do
      client.close

      expect { client.input(type: "stdin", data: "x") }.to raise_error(described_class::ConnectionError)
    end
  end

  describe "#close" do
    it "is idempotent" do
      relay = RuntimeTerminalFakeRelay.new
      session = terminal_session(relay_address: relay.address)
      client = described_class.new(session)

      expect { client.close; client.close }.not_to raise_error
    ensure
      relay&.stop
    end
  end
end
