require "rails_helper"

RSpec.describe "runtime relay daemon safety", :ci_only do
  class RecordingDaemon
    attr_accessor :barrier
    attr_reader :media, :bytes

    def initialize
      @media = []
      @bytes = []
      @record_lock = Mutex.new
    end

    def emit_media(**fields)
      barrier.wait(:emitter_holds_context_lock)
      @record_lock.synchronize { media << fields }
    end

    def emit_bytes(**fields)
      @record_lock.synchronize { bytes << fields }
    end
  end

  it "admits at most max_inflight requests when requests race" do
    release = Queue.new
    handler = ->(_method, _params, _context) { release.pop }
    registry = Class.new do
      define_singleton_method(:fetch) { |_key| handler }
      define_singleton_method(:keys) { [ "test" ] }
    end
    transport = Class.new do
      attr_reader :sent
      def initialize = @sent = Queue.new
      def send_text(json) = sent << JSON.parse(json)
    end.new
    daemon = RuntimeRelay::Daemon.new(url: "ws://localhost/relay", token: "token", worker_key: "worker",
      connector: ->(*) { }, registry:, max_inflight: 3)
    daemon.instance_variable_set(:@transport, transport)
    requests = 8.times.map do |index|
      lambda do |barrier|
        barrier.wait(:requests_ready_to_admit)
        daemon.send(:serve_request, "id" => "request-#{index}", "handler" => "test", "method" => "run",
          "deadline_ms" => 10_000)
      end
    end

    run_concurrent_writers(requests, checkout_connections: false)

    expect(daemon.instance_variable_get(:@inflight).size).to eq(3)
    responses = []
    responses << transport.sent.pop until transport.sent.empty?
    expect(responses.count { |frame| frame.dig("error", "code") == "overloaded" }).to eq(5)
  ensure
    3.times { release << true } if release
  end

  it "admits only one request when duplicate ids race" do
    release = Queue.new
    started = Queue.new
    handler = lambda do |_method, _params, _context|
      started << true
      release.pop
    end
    registry = Class.new do
      define_singleton_method(:fetch) { |_key| handler }
      define_singleton_method(:keys) { [ "test" ] }
    end
    daemon = RuntimeRelay::Daemon.new(url: "ws://localhost/relay", token: "token", worker_key: "worker",
      connector: ->(*) { }, registry:, max_inflight: 3)
    requests = 8.times.map do
      lambda do |barrier|
        barrier.wait(:duplicate_requests_ready_to_admit)
        daemon.send(:serve_request, "id" => "duplicate", "handler" => "test", "method" => "run",
          "deadline_ms" => 10_000)
      end
    end

    run_concurrent_writers(requests, checkout_connections: false)

    expect(started.pop(timeout: 1)).to be(true)
    expect(started.pop(timeout: 0.2)).to be_nil
    expect(daemon.instance_variable_get(:@inflight).size).to eq(1)
  ensure
    8.times { release << true } if release
  end

  it "queues no media or bytes after cancellation returns" do
    recorder = RecordingDaemon.new
    context = RuntimeRelay::Daemon::Context.new(recorder, "session", Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10)
    writers = [
      ->(barrier) { recorder.barrier = barrier; context.emit_media(codec: "mjpeg", ts: 1, key: true, data: "before") },
      ->(barrier) { barrier.wait(:emitter_holds_context_lock); context.cancel! }
    ]

    run_concurrent_writers(writers, checkout_connections: false)
    queued_when_cancel_returned = [ recorder.media.size, recorder.bytes.size ]

    context.emit_media(codec: "mjpeg", ts: 2, key: false, data: "after")
    context.emit_bytes("after")
    expect([ recorder.media.size, recorder.bytes.size ]).to eq(queued_when_cancel_returned)
    expect(context).to be_cancelled
  end
end
