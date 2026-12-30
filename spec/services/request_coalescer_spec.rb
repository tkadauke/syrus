require "rails_helper"

RSpec.describe RequestCoalescer do
  after { described_class.reset! }

  def release_when_waiting(follower, release)
    Timeout.timeout(60, RuntimeError, "Follower never blocked on the in-flight request") do
      Thread.pass while follower.status == "run"
    end
  ensure
    release << true
  end

  it "runs the block for a single caller and reports it as the leader" do
    result, coalesced = described_class.call("solo") { 42 }

    expect(result).to eq(42)
    expect(coalesced).to eq(false)
  end

  it "collapses concurrent calls for the same key into one block execution" do
    calls = Concurrent::AtomicFixnum.new(0)
    release = Queue.new
    entered = Queue.new

    leader = Thread.new do
      described_class.call("job:1:workflows") do
        calls.increment
        entered << true
        release.pop
        "computed-result"
      end
    end

    raise "Leader did not enter the request" unless entered.pop(timeout: 60)

    follower_result = nil
    follower_coalesced = nil
    follower = Thread.new do
      follower_result, follower_coalesced = described_class.call("job:1:workflows") { calls.increment; "follower-should-not-run" }
    end

    release_when_waiting(follower, release)

    leader_result, leader_coalesced = leader.value
    follower.join

    expect(calls.value).to eq(1)
    expect(leader_result).to eq("computed-result")
    expect(leader_coalesced).to eq(false)
    expect(follower_result).to eq("computed-result")
    expect(follower_coalesced).to eq(true)
  end

  it "does not collapse calls for different keys" do
    calls = Concurrent::AtomicFixnum.new(0)

    entered = Queue.new
    release = Queue.new
    workers = [ "a", "b" ].map do |key|
      Thread.new do
        described_class.call(key) do
          entered << key
          release.pop
          calls.increment
        end
      end
    end
    begin
      expect(workers.map { entered.pop(timeout: 60) }).to contain_exactly("a", "b")
    ensure
      workers.each { release << true }
    end
    results = workers.map(&:value)

    expect(calls.value).to eq(2)
    expect(results.map(&:first)).to contain_exactly(1, 2)
    expect(results.map(&:last)).to eq([ false, false ])
  end

  it "propagates the leader's error to every waiter and clears the entry so a later call can retry" do
    release = Queue.new
    entered = Queue.new

    failure = RuntimeError.new("boom")
    leader = Thread.new do
      Thread.current.report_on_exception = false
      described_class.call("job:1:workflows") do
        entered << true
        release.pop
        raise failure
      end
    end

    raise "Leader did not enter the request" unless entered.pop(timeout: 60)

    follower = Thread.new do
      Thread.current.report_on_exception = false
      described_class.call("job:1:workflows") { "unreachable" }
    end
    release_when_waiting(follower, release)

    expect { leader.value }.to raise_error(failure)
    expect { follower.value }.to raise_error(failure)

    result, coalesced = described_class.call("job:1:workflows") { "fresh" }
    expect(result).to eq("fresh")
    expect(coalesced).to eq(false)
  end
end
