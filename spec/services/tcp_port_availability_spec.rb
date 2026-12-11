require "rails_helper"

RSpec.describe TcpPortAvailability do
  it "reports whether a TCP port can be bound" do
    server = TCPServer.new("127.0.0.1", 0)

    expect(described_class.available?(server.local_address.ip_port)).to be(false)

    port = server.local_address.ip_port
    server.close
    expect(described_class.available?(port)).to be(true)
  ensure
    server&.close unless server&.closed?
  end

  it "treats a port bound only on IPv6 loopback as taken" do
    server = begin
      TCPServer.new("::1", 0)
    rescue Errno::EADDRNOTAVAIL, Errno::EAFNOSUPPORT
      skip "this host has no IPv6 loopback"
    end

    expect(described_class.available?(server.local_address.ip_port)).to be(false)
  ensure
    server&.close unless server&.closed?
  end
end
