require "socket"
require "json"

# A tiny HTTP server for the built-in step specs. A route is a block that
# receives the parsed request and returns [status, headers, body] (or sleeps
# first to simulate a slow upstream). Every request is kept in `requests`.
class HttpStub
  Request = Struct.new(:method, :path, :headers, :body, keyword_init: true)

  attr_reader :requests, :port

  def initialize(&router)
    @router = router
    @requests = []
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @thread = Thread.new { serve }
  end

  def host = "127.0.0.1:#{port}"
  def base_url = "http://#{host}"
  def stop = (@thread.kill; @server.close unless @server.closed?)

  private

  def serve
    loop { Thread.new(@server.accept) { |socket| handle(socket) } }
  rescue IOError, Errno::EBADF
    nil
  end

  def handle(socket)
    request = read_request(socket)
    @requests << request
    status, headers, body = @router.call(request)
    body = body.is_a?(String) ? body : JSON.generate(body)
    lines = [ "HTTP/1.1 #{status} X", "content-length: #{body.bytesize}", "connection: close" ]
    headers.to_h.each { |name, value| lines << "#{name}: #{value}" }
    socket.write(lines.join("\r\n") + "\r\n\r\n" + body)
  rescue Errno::EPIPE, Errno::ECONNRESET
    nil
  ensure
    socket.close unless socket.closed?
  end

  def read_request(socket)
    request_line = socket.gets.to_s
    headers = {}
    while (line = socket.gets) && line != "\r\n"
      name, value = line.chomp.split(": ", 2)
      headers[name.downcase] = value
    end
    body = headers["content-length"] ? socket.read(headers["content-length"].to_i) : ""
    method, path = request_line.split(" ")
    Request.new(method: method, path: path, headers: headers, body: body)
  end
end

# The credentialed requests of a run are made from Ruby, so VCR would otherwise
# refuse them against the local stub.
VCR.configure { |config| config.ignore_localhost = true } if defined?(VCR)
