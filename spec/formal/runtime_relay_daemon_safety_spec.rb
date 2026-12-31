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

  # The public transport loop dispatches serially. Join all admitted requests
  # after racing admission so a late duplicate cannot escape the assertion.
  def finish_handlers(handlers)
    until handlers.empty?
      task = handlers.pop
      expect(task.join(60)).to be_truthy, "relay request did not complete after its handler was released"
      task.value
    end
  end

  it "admits at most max_inflight requests when requests race" do
    release = Queue.new
    started = Queue.new
    handler = ->(_method, _params, _context) { started << true; release.pop }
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
    handlers = Queue.new
    requests = 8.times.map do |index|
      lambda do |barrier|
        barrier.wait(:requests_ready_to_admit)
        task = daemon.send(:serve_request, "id" => "request-#{index}", "handler" => "test", "method" => "run",
          "deadline_ms" => 120_000)
        handlers << task if task.is_a?(Thread)
      end
    end

    run_concurrent_writers(requests, checkout_connections: false, timeout: 60, barrier_timeout: 60)

    release.close
    finish_handlers(handlers)
    expect(started.size).to eq(3)
    responses = []
    responses << transport.sent.pop until transport.sent.empty?
    expect(responses.count { |frame| frame.dig("error", "code") == "overloaded" }).to eq(5)
  ensure
    release&.close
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
    handlers = Queue.new
    requests = 8.times.map do
      lambda do |barrier|
        barrier.wait(:duplicate_requests_ready_to_admit)
        task = daemon.send(:serve_request, "id" => "duplicate", "handler" => "test", "method" => "run",
          "deadline_ms" => 120_000)
        handlers << task if task.is_a?(Thread)
      end
    end

    run_concurrent_writers(requests, checkout_connections: false, timeout: 60, barrier_timeout: 60)

    release.close
    finish_handlers(handlers)
    expect(started.size).to eq(1)
  ensure
    release&.close
  end

  it "queues no media or bytes after cancellation returns" do
    recorder = RecordingDaemon.new
    context = RuntimeRelay::Daemon::Context.new(recorder, "session", Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10)
    writers = [
      ->(barrier) { recorder.barrier = barrier; context.emit_media(codec: "mjpeg", ts: 1, key: true, data: "before") },
      ->(barrier) { barrier.wait(:emitter_holds_context_lock); context.cancel! }
    ]

    run_concurrent_writers(writers, checkout_connections: false, timeout: 60, barrier_timeout: 60)
    queued_when_cancel_returned = [ recorder.media.size, recorder.bytes.size ]

    context.emit_media(codec: "mjpeg", ts: 2, key: false, data: "after")
    context.emit_bytes("after")
    expect([ recorder.media.size, recorder.bytes.size ]).to eq(queued_when_cancel_returned)
    expect(context).to be_cancelled
  end
end
