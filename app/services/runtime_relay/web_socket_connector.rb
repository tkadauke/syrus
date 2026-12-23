require "openssl"
require "socket"
require "uri"
require "websocket/driver"

module RuntimeRelay
  # Real network transport for the daemon: a WebSocket (TLS for anything but
  # loopback) speaking the Action Cable protocol to RuntimeRelay::Channel. The
  # bearer credential travels in the Authorization header, never the URL.
  #
  # NOT exercised by the automated specs, which drive the daemon through an
  # in-process fake transport; verify it against a real deployment.
  class WebSocketConnector
    IDENTIFIER = { channel: "RuntimeRelay::Channel" }.to_json.freeze
    CONNECT_TIMEOUT = 10

    class Transport
      Adapter = Struct.new(:url, :socket) do
        def write(data) = socket.write(data)
      end

      def initialize(uri, token)
        @uri = uri
        @messages = []
        @state = :connecting
        @socket = open_socket
        @driver = WebSocket::Driver.client(Adapter.new(uri.to_s, @socket))
        @driver.set_header("Authorization", "Bearer #{token}")
        @driver.on(:open) { @state = :open }
        @driver.on(:close) { @state = :closed }
        @driver.on(:error) { @state = :closed }
        @driver.on(:message) { |event| route(event.data) }
        @driver.start
        pump_until(CONNECT_TIMEOUT) { @state != :connecting }
        raise Daemon::AuthenticationFailed, "relay rejected the connection (check the credential)" unless @state == :open

        @driver.text({ command: "subscribe", identifier: IDENTIFIER }.to_json)
        pump_until(CONNECT_TIMEOUT) { @subscribed || @state == :closed }
        raise Daemon::AuthenticationFailed, "relay rejected the subscription" unless @subscribed
      end

      def send_text(json)
        @driver.text({ command: "message", identifier: IDENTIFIER, data: { f: json }.to_json }.to_json)
      end

      def receive(timeout)
        return @messages.shift unless @messages.empty?
        return :closed if @state == :closed

        pump(timeout)
        return @messages.shift unless @messages.empty?

        @state == :closed ? :closed : nil
      end

      def close
        @driver&.close
        @socket&.close
      rescue StandardError
        nil
      end

      private

      def open_socket
        port = @uri.port || (secure? ? 443 : 80)
        tcp = Socket.tcp(@uri.host.delete_prefix("[").delete_suffix("]"), port, connect_timeout: CONNECT_TIMEOUT)
        return tcp unless secure?

        context = OpenSSL::SSL::SSLContext.new
        context.set_params(verify_mode: OpenSSL::SSL::VERIFY_PEER)
        ssl = OpenSSL::SSL::SSLSocket.new(tcp, context)
        ssl.hostname = @uri.host
        ssl.sync_close = true
        ssl.connect
        ssl.post_connection_check(@uri.host)
        ssl
      end

      def secure? = %w[wss https].include?(@uri.scheme)

      def pump_until(seconds)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        until yield
          raise Daemon::Error, "relay connection timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          pump(0.1)
        end
      end

      def pump(timeout)
        return unless IO.select([ @socket.respond_to?(:to_io) ? @socket.to_io : @socket ], nil, nil, timeout) || (@socket.respond_to?(:pending) && @socket.pending.to_i.positive?)

        data = @socket.read_nonblock(16_384, exception: false)
        case data
        when :wait_readable, :wait_writable then nil
        when nil then @state = :closed
        else @driver.parse(data)
        end
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        @state = :closed
      end

      def route(raw)
        message = JSON.parse(raw)
        case message["type"]
        when "confirm_subscription" then @subscribed = true
        when "reject_subscription" then @state = :closed
        when "disconnect" then @state = :closed
        when "ping", "welcome" then nil
        else
          frame = message["message"]
          @messages << frame["f"] if frame.is_a?(Hash) && frame["f"].is_a?(String)
        end
      rescue JSON::ParserError
        nil
      end
    end

    # Callable for Daemon's `connector:`.
    def call(url, token) = Transport.new(URI.parse(Daemon.validate_url!(url).to_s.sub(/\Ahttp/, "ws")), token)
    def self.call(url, token) = new.call(url, token)
  end
end
