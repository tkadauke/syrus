module Probes
  # A package registry is reachable over TLS from this host. Reachable means a
  # TCP connection to port 443 of any listed host opens; every host failing is
  # the outage a transient prepare failure waits out.
  class Network < Base
    probe_name :network

    HOSTS = %w[registry.npmjs.org rubygems.org].freeze
    CONNECT_TIMEOUT = 3

    # Seam for specs: a callable taking a host, true when it connects.
    class_attribute :connector, default: lambda { |host|
      Socket.tcp(host, 443, connect_timeout: CONNECT_TIMEOUT) { true }
    }

    def call(hosts: HOSTS, **)
      reachable = hosts.select { |host| connects?(host) }
      return passed(evidence: { reachable: reachable }) if reachable.any?

      failed(:network_unreachable, evidence: { hosts: hosts })
    end

    private

    def connects?(host)
      self.class.connector.call(host)
    rescue SocketError, SystemCallError, IOError, Timeout::Error
      false
    end
  end
end
