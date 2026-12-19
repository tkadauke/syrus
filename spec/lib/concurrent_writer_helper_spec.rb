require "rails_helper"

RSpec.describe ConcurrentWriterHelper, :ci_only do
  self.use_transactional_tests = false

  it "holds callers at a named point until all callers arrive" do
    events = Queue.new
    delayed = Queue.new
    callers = [
      ->(barrier) { events << :first_arrived; barrier.wait(:lookup); events << :first_released },
      lambda do |barrier|
        delayed.pop
        events << :second_arrived
        barrier.wait(:lookup)
        events << :second_released
      end
    ]
    releaser = Thread.new do
      loop do
        break if events.size.positive?
        Thread.pass
      end
      delayed << true
    end

    run_concurrent_writers(callers)
    observed = 4.times.map { events.pop }

    expect(observed.index(:first_released)).to be > observed.index(:second_arrived)
  ensure
    releaser&.kill&.join
  end

  it "re-raises a caller error after cleaning up" do
    cleaned = false
    failure = Class.new(StandardError).new("writer failed")

    expect do
      run_concurrent_writers([ ->(_barrier) { raise failure } ], cleanup: -> { cleaned = true })
    end.to raise_error(failure)
    expect(cleaned).to be(true)
  end
end
