# In-process stand-ins for the two ends of the runtime relay, so every spec
# exercises the real Protocol, Hub::Link and Daemon with no network.
module RuntimeRelayFake
  # A daemon-side transport wired straight into a hub-side Link: what the daemon
  # sends is handed to link.receive, what the link transmits is queued for the
  # daemon to read, exactly as the WebSocket would deliver them.
  class LoopbackTransport
    attr_reader :link, :sent, :closed

    def initialize(authorized_key:, hub_host: "hub-1")
      @inbox = Queue.new
      @sent = []
      @closed = false
      @link = RuntimeRelay::Hub::Link.new(
        authorized_key: authorized_key,
        transmit: ->(json) { @inbox << json },
        closer: ->(reason) { @inbox << :closed; @closed_reason = reason },
        hub_host: hub_host
      )
    end

    def closed_reason = @closed_reason

    def send_text(json)
      @sent << json
      @link.receive(json)
    end

    def receive(timeout)
      @inbox.pop(timeout: timeout)
    end

    def close
      @closed = true
      @link.disconnected!
    end
  end

  # Plays the hub's timer: pumps links so pending calls get dispatched.
  class Pumper
    def initialize(*links, interval: 0.01)
      @links = links
      @stop = false
      @thread = Thread.new do
        Thread.current.report_on_exception = false
        until @stop
          @links.each(&:pump)
          sleep interval
        end
      end
    end

    def stop
      @stop = true
      @thread.join(2)
    end
  end

  # Runs a Daemon on a thread; yields the daemon, always stops it.
  def with_daemon(daemon)
    thread = Thread.new do
      Thread.current.report_on_exception = false
      daemon.run
    end
    yield daemon
  ensure
    daemon.stop
    thread&.join(3)
    thread&.kill if thread&.alive?
  end

  def wait_until(timeout: 3)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until (value = yield)
      raise "condition not met within #{timeout}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
    value
  end
end
