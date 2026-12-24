require "socket"

# A reachability preflight for a failed prepare command. Prepare commands are
# written by each repository, so Syrus cannot make them report structured
# output; instead, after a command has failed, it asks the network directly
# whether the package registries are reachable from this worker. A prepare
# failure is "network transient" only when this probe fails -- never because
# the command's output mentioned a connection error.
module PrepareNetworkProbe
  # Public registries a dependency install talks to. The probe fails only when
  # none of them accepts a TCP connection, i.e. the worker has lost its
  # network, not when one registry has a bad day.
  HOSTS = %w[registry.npmjs.org rubygems.org pypi.org github.com].freeze
  PORT = 443
  CONNECT_TIMEOUT = 3.0

  module_function

  # Returns the failure payload with a "network_probe" entry:
  # { "reachable" => Boolean, "hosts" => { host => Boolean } }.
  # Stopped, killed and timed-out commands are not probed: none of them is a
  # network claim.
  def attach(failure, connector: method(:reachable?))
    failure = failure.to_h.stringify_keys
    return failure if failure["stopped"] || failure["operator_killed"] || failure["timed_out"] || failure["aliveness_failed"]

    failure.merge("network_probe" => call(connector: connector))
  end

  def call(connector: method(:reachable?))
    results = HOSTS.map { |host| Thread.new { [ host, !!connector.call(host, PORT) ] } }.to_h { |thread| thread.value }
    { "reachable" => results.values.any?, "hosts" => results }
  end

  def reachable?(host, port)
    Socket.tcp(host, port, connect_timeout: CONNECT_TIMEOUT) { true }
  rescue SystemCallError, SocketError, IOError
    false
  end
end
