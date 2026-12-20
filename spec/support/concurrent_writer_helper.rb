# frozen_string_literal: true

require "timeout"

module ConcurrentWriterHelper
  class Barrier
    def initialize(callers:, timeout:)
      @callers = callers
      @timeout = timeout
      @arrivals = Hash.new(0)
      @mutex = Mutex.new
      @condition = ConditionVariable.new
    end

    # Pause a caller at a named interleaving point until every caller has
    # arrived there. A timeout releases callers when serialization prevents a
    # later caller from reaching the point.
    def wait(point)
      @mutex.synchronize do
        @arrivals[point] += 1
        @condition.broadcast
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
        while @arrivals[point] < @callers
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break unless remaining.positive?

          @condition.wait(@mutex, remaining)
        end
      end
    end
  end

  # Runs each callable on its own thread and, by default, a checked-out database connection.
  # Callables receive a Barrier and can call `wait(:name)` at the lookup or
  # mutation that must be forced into a dangerous interleaving.
  def run_concurrent_writers(callers, timeout: 5, barrier_timeout: 0.2, cleanup: nil,
                             checkout_connections: true)
    barrier = Barrier.new(callers: callers.size, timeout: barrier_timeout)
    ready = Queue.new
    start = Queue.new
    errors = Queue.new
    threads = callers.map do |caller|
      Thread.new do
        invoke = lambda do
          ready << true
          start.pop
          caller.call(barrier)
        end
        if checkout_connections
          ActiveRecord::Base.connection_pool.with_connection { invoke.call }
        else
          invoke.call
        end
      rescue StandardError => error
        errors << error
      end
    end

    callers.size.times { ready.pop }
    callers.size.times { start << true }
    threads.each do |thread|
      next if thread.join(timeout)

      raise Timeout::Error, "concurrent writer did not finish within #{timeout} seconds"
    end
    raise errors.pop unless errors.empty?
    yield if block_given?
  ensure
    threads&.each { |thread| thread.kill.join if thread.alive? }
    cleanup&.call
    ActiveRecord::Base.connection_handler.clear_all_connections! if checkout_connections
  end
end

RSpec.configure do |config|
  config.include ConcurrentWriterHelper
end
