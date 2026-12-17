# frozen_string_literal: true

# The worker's end of the execution broker, run as a plain process so the
# worker's process supervision -- timeouts, silence detection, output
# streaming, operator kills -- treats a container like any other command.
#
#   ruby exec_client.rb                 # run spec JSON read from stdin
#   ruby exec_client.rb --spec-json J   # run spec J
#   ruby exec_client.rb --info          # print the broker's /v1/info
#
# The broker address ("unix:/path" or "http://host:port") comes from
# --broker or SYRUS_CONTAINER_EXECUTION_BROKER, the token from --token-file,
# SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN or
# SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN_FILE. The
# container's output becomes this process's stdout and stderr and its exit
# status this process's. TERM, INT and the like are forwarded to the
# container; when this process dies the broker sees the connection close and
# removes the container.
#
# Standalone on purpose: no Rails, no gems, so it starts fast and runs
# anywhere the worker's Ruby does.

require "json"
require "socket"
require "uri"

module ContainerExecution
  module ExecClient
    STDOUT_FRAME = 1
    STDERR_FRAME = 2
    EXIT_FRAME = 3
    ERROR_FRAME = 4
    # The status Docker's own client uses when the daemon, not the command,
    # failed.
    BROKER_FAILURE = 125
    FORWARDED_SIGNALS = %w[TERM INT HUP QUIT USR1 USR2 URG].freeze

    class Error < StandardError; end

    module_function

    def main(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr, env: ENV)
      options = parse(argv)
      address = options[:broker] || env["SYRUS_CONTAINER_EXECUTION_BROKER"]
      raise Error, "no broker address" if address.to_s.empty?

      connection = Connection.new(address, token(options, env))
      return info(connection, stdout) if options[:info]

      raw = options[:spec_json] || stdin.read
      name = JSON.parse(raw).fetch("name")
      forwarder = SignalForwarder.new(connection, name, stderr)
      forwarder.install
      begin
        run(connection, raw, stdout, stderr)
      ensure
        forwarder.uninstall
      end
    rescue Error, KeyError, JSON::ParserError, SystemCallError, IOError => e
      stderr.write("syrus-exec: #{e.message}\n")
      BROKER_FAILURE
    end

    def parse(argv)
      options = {}
      args = argv.dup
      until args.empty?
        case (flag = args.shift)
        when "--info" then options[:info] = true
        when "--spec-json" then options[:spec_json] = args.shift
        when "--broker" then options[:broker] = args.shift
        when "--token-file" then options[:token_file] = args.shift
        else raise Error, "unknown argument #{flag}"
        end
      end
      options
    end

    def token(options, env)
      file = options[:token_file] || env["SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN_FILE"]
      value = file.to_s.empty? ? env["SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN"] : File.read(file).strip
      raise Error, "no broker token" if value.to_s.empty?

      value
    end

    def info(connection, stdout)
      status, body = connection.request("GET", "/v1/info")
      raise Error, "broker answered #{status}: #{body.read_all}" unless status == 200

      stdout.write(body.read_all)
      0
    end

    def run(connection, raw, stdout, stderr)
      status, body = connection.request("POST", "/v1/runs", raw)
      unless status == 200
        message = JSON.parse(body.read_all)["error"] rescue nil
        raise Error, "broker refused the run (#{status}): #{message}"
      end

      loop do
        header = body.read_exactly(5)
        raise Error, "broker connection closed before the run finished" if header.nil?

        kind = header.getbyte(0)
        payload = body.read_exactly(header.byteslice(1, 4).unpack1("N")) || ""
        case kind
        when STDOUT_FRAME then write(stdout, payload)
        when STDERR_FRAME then write(stderr, payload)
        when EXIT_FRAME then return Integer(JSON.parse(payload).fetch("exit_code"))
        when ERROR_FRAME then raise Error, JSON.parse(payload).fetch("error")
        end
      end
    end

    def write(io, payload)
      io.write(payload)
      io.flush
    end

    # One HTTP/1.1 request per connection, over a Unix socket or TCP.
    class Connection
      def initialize(address, token)
        @address = address
        @token = token
      end

      def request(method, path, body = nil)
        socket = open_socket
        headers = [ "#{method} #{path} HTTP/1.1", "Host: broker", "Authorization: Bearer #{@token}", "Connection: close" ]
        headers += [ "Content-Type: application/json", "Content-Length: #{body.bytesize}" ] if body
        socket.write(headers.join("\r\n") + "\r\n\r\n")
        socket.write(body) if body
        status = socket.gets.to_s[/\AHTTP\/1\.[01] (\d{3})/, 1]
        raise Error, "broker sent no HTTP response" unless status

        response_headers = {}
        while (line = socket.gets) && line != "\r\n"
          key, value = line.split(":", 2)
          response_headers[key.downcase] = value.to_s.strip
        end
        [ Integer(status), Body.new(socket, chunked: response_headers["transfer-encoding"].to_s.include?("chunked")) ]
      end

      private

      def open_socket
        if @address.start_with?("unix:")
          UNIXSocket.new(@address.delete_prefix("unix:"))
        else
          uri = URI.parse(@address)
          TCPSocket.new(uri.host, uri.port)
        end
      rescue SystemCallError => e
        raise Error, "cannot reach the broker at #{@address}: #{e.message}"
      end
    end

    # A response body, decoding chunked transfer encoding.
    class Body
      def initialize(socket, chunked:)
        @socket = socket
        @chunked = chunked
        @buffer = +"".b
        @done = false
      end

      # Exactly n bytes, or nil at the end of the body.
      def read_exactly(count)
        fill while @buffer.bytesize < count && !@done
        return nil if @buffer.bytesize < count

        @buffer.slice!(0, count)
      end

      def read_all
        fill until @done
        @buffer.slice!(0, @buffer.bytesize).force_encoding(Encoding::UTF_8)
      end

      private

      def fill
        return fill_plain unless @chunked

        size = @socket.gets.to_s.strip.split(";", 2).first.to_s
        return @done = true if size.empty? || size.to_i(16).zero?

        @buffer << read_socket(size.to_i(16))
        @socket.read(2)
      end

      def fill_plain
        chunk = @socket.readpartial(64 * 1024)
        @buffer << chunk.b
      rescue EOFError
        @done = true
      end

      def read_socket(count)
        data = @socket.read(count)
        raise Error, "broker connection closed mid-frame" if data.nil? || data.bytesize < count

        data.b
      end
    end

    # Signal handlers may not do IO, so they write the signal's name to a
    # pipe and a thread forwards it to the broker.
    class SignalForwarder
      def initialize(connection, name, stderr)
        @connection = connection
        @name = name
        @stderr = stderr
        @previous = {}
      end

      def install
        @reader, @writer = IO.pipe
        FORWARDED_SIGNALS.each do |signal|
          @previous[signal] = trap(signal) { @writer.write_nonblock("#{signal}\n", exception: false) }
        end
        @thread = Thread.new { forward_signals }
      end

      def uninstall
        @previous.each { |signal, handler| trap(signal, handler || "DEFAULT") }
        @writer&.close
        @thread&.join(1)
      end

      private

      def forward_signals
        while (signal = @reader.gets)
          status, = @connection.request("POST", "/v1/runs/#{@name}/signal?signal=#{signal.strip}")
          @stderr.write("syrus-exec: could not forward #{signal.strip} (#{status})\n") unless status == 204
        end
      rescue StandardError => e
        @stderr.write("syrus-exec: forwarding signals stopped: #{e.message}\n")
      end
    end
  end
end

exit(ContainerExecution::ExecClient.main(ARGV)) if $PROGRAM_NAME == __FILE__
