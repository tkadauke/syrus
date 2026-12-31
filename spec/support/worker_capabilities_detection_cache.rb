require_relative "spec_world"

# WorkerCapabilities memoizes its capability and version probe results for the life of the process
# (see app/services/worker_capabilities.rb): detection spawns a subprocess per
# probe and fingerprints run for every immutable checkout, so re-probing would
# pay for subprocesses to learn answers that cannot change without a
# restart.
#
# That memo outlives an example. Any spec that stubs `command_available?` to
# simulate a fleet with or without a given tool would otherwise read whatever
# the first example in the process detected, making the result depend on run
# order. Reset before every example so probe stubs mean what they say.
#
# Resetting the memo made every example that reads this worker's capabilities
# spawn every probe again: some thirty subprocesses, seconds of an example
# that never asked about a tool. So the harness keeps each probe's capture for
# the process, below the memo it resets: a probe's answer cannot change while
# the process runs unless PATH does, which is part of the key. A spec that
# stubs `command_available?` or `capability_probe` still decides what
# detection sees (rspec-mocks stubs in front of a prepended module, which is
# why this one is public), and one that stubs ProcessRunner gets a real
# probe through its stub.
module WorkerCapabilitiesProbeCache
  CAPTURES = {}

  def self.process_runner_stubbed?
    space = RSpec::Mocks.space
    space.registered?(ProcessRunner) || !space.any_instance_recorder_for(ProcessRunner, true).nil?
  end

  def capability_probe(command, timeout: WorkerCapabilities::PROBE_TIMEOUT_SECONDS)
    return super if WorkerCapabilitiesProbeCache.process_runner_stubbed?

    key = [ command, timeout, ENV.fetch("PATH", "") ]
    CAPTURES.fetch(key) { CAPTURES[key] = super }
  end
end

WorkerCapabilities.singleton_class.prepend(WorkerCapabilitiesProbeCache)

SpecWorld.part(:worker_capabilities_detection_cache) { WorkerCapabilities.reset_detection_cache! }
