require "rails_helper"

RSpec.describe Mcp::Tools::AgentPreviewRegistry do
  after { described_class.reset! }

  it "reserves distinct ports for concurrent default allocations" do
    allow(TcpPortAvailability).to receive(:available?).and_return(true)
    first_allocated = Queue.new
    release_first = Queue.new
    ports = Queue.new

    first = Thread.new do
      described_class.with_available_port(30_001) do |port|
        ports << port
        first_allocated << true
        release_first.pop
      end
    end
    first_allocated.pop
    second = Thread.new { described_class.with_available_port(30_001) { |port| ports << port } }
    second.join
    release_first << true
    first.join

    expect(2.times.map { ports.pop }).to contain_exactly(30_001, 30_002)
  end

  it "skips a port already bound by another process" do
    server = TCPServer.new("127.0.0.1", 0)

    described_class.with_available_port(server.local_address.ip_port) do |port|
      expect(port).to be > server.local_address.ip_port
    end
  ensure
    server&.close
  end
end
