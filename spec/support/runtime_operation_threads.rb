# RuntimeSessions::Operation runs the provider call, its heartbeat and a late
# completion on threads that outlive #call. In the test process every thread
# shares one database connection, and SQLite hands the next example the same
# row ids after the rollback, so a thread left running writes into the next
# example's session and holds its control barrier. That wedged whole rspec
# shards until the grader's silent timeout.
#
# Wait for them after every example, before the transaction rolls back. An
# example that leaves one blocked (a provider stub it never released) fails
# here, naming itself, instead of hanging some later example.
module Syrus
  module SpecSupport
    module RuntimeOperationThreads
      DRAIN_SECONDS = 5

      def self.drain!
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DRAIN_SECONDS
        RuntimeSessions::Operation.background_threads.each do |thread|
          thread.join([ deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0 ].max)
        end
        stuck = RuntimeSessions::Operation.background_threads
        return if stuck.empty?

        frames = stuck.map { |thread| (thread.backtrace || []).grep(%r{/(app|spec)/}).first(3).join("\n    ") }
        stuck.each(&:kill).each { |thread| thread.join(1) }
        raise "left #{stuck.size} RuntimeSessions::Operation thread(s) running after #{DRAIN_SECONDS}s; " \
              "release every provider stub the example blocks:\n    #{frames.join("\n  --\n    ")}"
      end
    end
  end
end

RSpec.configure do |config|
  config.after do
    Syrus::SpecSupport::RuntimeOperationThreads.drain! if defined?(RuntimeSessions::Operation)
  end
end
