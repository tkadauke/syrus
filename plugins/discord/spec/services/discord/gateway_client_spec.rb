require "rails_helper"

RSpec.describe Discord::GatewayClient do
  subject(:client) { described_class.new(token: "bot-token") }

  let(:outcomes) { [] }
  let(:frames) { [] }
  let(:signals) { Queue.new }

  # Drive the WebSocket callbacks from a script. A heartbeat or a socket
  # close releases the simulated blocking read during credential checks.
  def gateway
    callbacks = {}
    socket = instance_double(OpenSSL::SSL::SSLSocket, connect: true)
    allow(socket).to receive(:hostname=)
    allow(socket).to receive(:sync_close=)
    allow(socket).to receive(:close) { signals << :closed }
    allow(socket).to receive(:readpartial) do
      signal = signals.pop(timeout: 60)
      raise RSpec::Expectations::ExpectationNotMetError, "Gateway heartbeat never arrived" unless signal
      raise EOFError if signal == :closed

      "heartbeat received"
    end

    driver = instance_double(WebSocket::Driver::Client, close: nil)
    allow(driver).to receive(:on) { |name, &handler| callbacks[name] = handler }
    allow(driver).to receive(:text) do |json|
      frame = JSON.parse(json)
      frames << frame
      signals << :heartbeat if frame["op"] == described_class::OP_HEARTBEAT
    end
    allow(driver).to receive(:parse) { callbacks.fetch(:close).call(close_event(1000)) }
    allow(driver).to receive(:start) do
      yield callbacks
    end
    allow(TCPSocket).to receive(:new).and_return(nil)
    allow(OpenSSL::SSL::SSLSocket).to receive(:new).and_return(socket)
    allow(WebSocket::Driver).to receive(:client).and_return(driver)
  end

  def close_event(code, reason = nil) = Struct.new(:code, :reason).new(code, reason)

  def dispatch(callbacks, **frame)
    callbacks.fetch(:message).call(Struct.new(:data).new(frame.to_json))
  end

  def ready(callbacks)
    dispatch(callbacks, op: 0, t: "READY", d: { session_id: "session-1" })
  end

  def run_close(code, reason: nil, established: true, reconnect: false)
    gateway do |callbacks|
      if outcomes.empty?
        ready(callbacks) if established
        dispatch(callbacks, op: 7) if reconnect
        callbacks.fetch(:close).call(close_event(code, reason))
        outcomes << [ client.run_outcome, client.reset_reconnect_backoff? ]
      else
        dispatch(callbacks, op: 10, d: {})
        callbacks.fetch(:close).call(close_event(1000))
      end
    end
    client.run
  end

  describe "Gateway close handling" do
    it "records fatal close codes and does not reconnect" do
      run_close(4014, reason: "Disallowed intents")

      expect(client).to be_fatal_close
      expect(client.fatal_close_code).to eq(4014)
      expect(client.fatal_close_reason).to eq("Disallowed intents")
      expect(client.run_outcome).to eq(:fatal_close)
      expect(frames).to be_empty
    end

    it "reconnects in-process for resumable close codes when a session exists" do
      run_close(4000)

      expect(client).not_to be_fatal_close
      expect(outcomes.first).to eq([ :resumable_close, false ])
      expect(frames).to include(include("op" => 6, "d" => include("session_id" => "session-1")))
    end

    it "does not reconnect in-process for resumable startup closes before a session exists" do
      run_close(1006, established: false)

      expect(client).not_to be_fatal_close
      expect(client.run_outcome).to eq(:startup_failure)
      expect(frames).to be_empty
    end

    it "marks ordinary post-session closes as backoff-resetting" do
      run_close(1000)

      expect(client.run_outcome).to eq(:closed)
      expect(client).to be_reset_reconnect_backoff
    end

    it "does not let a normal close event hide an explicit Gateway reconnect request" do
      run_close(1000, reconnect: true)

      expect(outcomes.first).to eq([ :gateway_reconnect_requested, false ])
      expect(frames).to include(include("op" => 6))
    end
  end

  describe "credential rotation and revocation" do
    def run_heartbeat(&stale_check)
      client = described_class.new(token: "bot-token", stale_check:)
      gateway do |callbacks|
        dispatch(callbacks, op: 10, d: { heartbeat_interval: 1 })
        ready(callbacks)
      end
      client.run
      client
    end

    it "closes the socket when the stale check turns true" do
      client = run_heartbeat { true }
      expect(client.run_outcome).to eq(:credential_changed)
      expect(frames).not_to include(include("op" => 1))
    end

    it "leaves the session alone while the credential is current" do
      client = run_heartbeat { false }
      expect(frames).to include(include("op" => 1))
      expect(client.run_outcome).to eq(:closed)
    end

    it "survives a failing stale check without ending the session" do
      client = run_heartbeat { raise "db down" }
      expect(frames).to include(include("op" => 1))
      expect(client.run_outcome).to eq(:closed)
    end

    it "ends #run with :credential_changed and does not resume in place" do
      client = run_heartbeat { true }
      expect(frames).not_to include(include("op" => 6))
      expect(client.run_outcome).to eq(:credential_changed)
    end
  end
end
