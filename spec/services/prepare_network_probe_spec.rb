require "rails_helper"

RSpec.describe PrepareNetworkProbe do
  let(:failed) { { "command" => "npm ci", "exit_status" => 1, "output_tail" => "" } }

  it "records reachable when any registry accepts a connection" do
    connector = ->(host, _port) { host == "rubygems.org" }

    expect(described_class.attach(failed, connector:).fetch("network_probe")).to include("reachable" => true)
  end

  it "records unreachable when no registry accepts a connection" do
    probe = described_class.attach(failed, connector: ->(_host, _port) { false }).fetch("network_probe")

    expect(probe).to include("reachable" => false)
    expect(probe.fetch("hosts").values).to all(eq(false))
  end

  it "does not probe a command that was stopped, killed or timed out" do
    %w[stopped operator_killed timed_out aliveness_failed].each do |flag|
      expect(described_class.attach(failed.merge(flag => true), connector: ->(*) { raise "probed" })).not_to have_key("network_probe")
    end
  end

  it "treats a refused connection as unreachable" do
    allow(Socket).to receive(:tcp).and_raise(Errno::ECONNREFUSED)
    allow(PrepareNetworkProbe).to receive(:reachable?).and_call_original

    expect(described_class.reachable?("rubygems.org", 443)).to eq(false)
  end
end
