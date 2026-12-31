# PrepareNetworkProbe opens real TCP connections to public registries. Specs
# never touch the network: by default every registry is reachable, so a failed
# prepare command is not read as network trouble. A spec that wants an
# outage stubs `PrepareNetworkProbe.reachable?` to return false.
require_relative "spec_world"

SpecWorld.part(:prepare_network_probe) { allow(PrepareNetworkProbe).to receive(:reachable?).and_return(true) }
