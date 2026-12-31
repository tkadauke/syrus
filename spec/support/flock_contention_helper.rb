module FlockContentionHelper
  # Try the contender's actual lock non-blocking first. Only release the
  # holder once the kernel confirms contention, then let the normal call
  # finish. A caller that skips the lock signals completion instead.
  def expect_serialized_flock(contender)
    events = Queue.new
    thread = nil
    allow_any_instance_of(File).to receive(:flock).and_wrap_original do |flock, mode|
      if Thread.current == thread && mode == File::LOCK_EX
        acquired = flock.call(mode | File::LOCK_NB)
        events << (acquired ? :acquired : :blocked)
      end
      flock.call(mode)
    end

    yield lambda {
      start = Queue.new
      thread = Thread.new do
        start.pop
        contender.call
      ensure
        events << :finished
      end
      start << true
      expect(events.pop(timeout: 60)).to eq(:blocked), "contender never observed the held lock"
    }

    expect(thread.join(60)).not_to be_nil, "contender did not finish after lock release"
    expect(thread.value).to eq(:prepared)
  ensure
    thread&.kill&.join if thread&.alive?
  end
end
