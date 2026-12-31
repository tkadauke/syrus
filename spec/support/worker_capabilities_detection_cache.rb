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
# why this one is public).
#
# A spec that stubs ProcessRunner sees every probe through its stub, and one
# it answers itself gets that answer. Most such stubs only watch for their own
# command and hand the rest to the real runner (`and_call_original`); when the
# real runner gets the probe unchanged, it answers from the same capture.
# Re-running every probe there cost each example of such a spec some fifteen
# subprocesses, two seconds on a Mac, where `xcrun` answers slowly.
module WorkerCapabilitiesProbeCache
  CAPTURES = {}
  PASSING_THROUGH = :worker_capabilities_probe_passing_through

  def self.process_runner_stubbed?
    space = RSpec::Mocks.space
    space.registered?(ProcessRunner) || capture_stubbed?
  end

  def self.capture_stubbed? = !RSpec::Mocks.space.any_instance_recorder_for(ProcessRunner, true).nil?

  def capability_probe(command, timeout: WorkerCapabilities::PROBE_TIMEOUT_SECONDS)
    key = [ command, timeout, ENV.fetch("PATH", "") ]
    return CAPTURES.fetch(key) { CAPTURES[key] = super } unless WorkerCapabilitiesProbeCache.process_runner_stubbed?

    previous = Thread.current[PASSING_THROUGH]
    Thread.current[PASSING_THROUGH] = key
    begin
      super
    ensure
      Thread.current[PASSING_THROUGH] = previous
    end
  end

  # The real runner a stubbed probe was handed to answers from the capture,
  # but only for the command and timeout the probe asked for: a stub that
  # swaps the command runs what it asked for. The answer is the runner's own
  # method, not one in this module, because rspec-mocks cannot stub a
  # prepended method for any instance, and specs stub ProcessRunner#capture.
  module RealRunner
    def initialize(command:, timeout:, **)
      super
      key = Thread.current[PASSING_THROUGH]
      return unless key && key.first(2) == [ command, timeout ] && !WorkerCapabilitiesProbeCache.capture_stubbed?

      Thread.current[PASSING_THROUGH] = nil
      define_singleton_method(:capture) do |*args, **kwargs, &block|
        CAPTURES.fetch(key) { CAPTURES[key] = super(*args, **kwargs, &block) }
      end
    end
  end
end

WorkerCapabilities.singleton_class.prepend(WorkerCapabilitiesProbeCache)
ProcessRunner.prepend(WorkerCapabilitiesProbeCache::RealRunner)

SpecWorld.part(:worker_capabilities_detection_cache) { WorkerCapabilities.reset_detection_cache! }
