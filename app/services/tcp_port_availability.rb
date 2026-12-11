require "socket"

# Checks whether a TCP port can be bound before a preview process is started.
# Callers that need to prevent concurrent allocations must still reserve the
# selected port while they spawn the process.
#
# The wildcard bind alone is not enough: on macOS (BSD sockets) binding
# 0.0.0.0 succeeds while another process holds the same port on 127.0.0.1, so
# a loopback-only listener would read as free. Every loopback address is
# probed as well; on Linux those probes merely repeat the wildcard's answer.
module TcpPortAvailability
  module_function

  LOOPBACK_HOSTS = ["127.0.0.1", "::1"].freeze

  def available?(port, host: "0.0.0.0")
    port = Integer(port)
    ([host] + LOOPBACK_HOSTS).uniq.all? { |candidate| bindable?(candidate, port) }
  end

  def bindable?(host, port)
    server = TCPServer.new(host, port)
    true
  rescue Errno::EADDRINUSE, Errno::EACCES
    false
  rescue Errno::EADDRNOTAVAIL, Errno::EAFNOSUPPORT
    # The host has no such address (e.g. IPv6 disabled), so nothing can be
    # listening on it.
    true
  ensure
    server&.close
  end
end
