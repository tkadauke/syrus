require "socket"

# Checks whether a TCP port can be bound before a preview process is started.
# Callers that need to prevent concurrent allocations must still reserve the
# selected port while they spawn the process.
module TcpPortAvailability
  module_function

  def available?(port, host: "0.0.0.0")
    server = TCPServer.new(host, Integer(port))
    true
  rescue Errno::EADDRINUSE, Errno::EACCES
    false
  ensure
    server&.close
  end
end
