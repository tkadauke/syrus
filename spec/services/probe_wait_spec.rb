require "rails_helper"

RSpec.describe ProbeWait do
  let(:now) { Time.zone.parse("2026-12-24 12:00:00") }
  let(:started_at) { now - 10.minutes }

  def result(status, retry_at: nil)
    Probes::Result.new(probe: :network, status: status, code: (status == :passed ? nil : :network_unreachable), retry_at: retry_at)
  end

  def decide(res, started: started_at, at: now)
    described_class.decide(result: res, started_at: started, now: at)
  end

  it "releases the wait as soon as the probe passes, whatever its age" do
    expect(decide(result(:passed))).to be_release
    expect(decide(result(:passed), started: now - 10.days)).to be_release
  end

  it "holds while the probe fails inside the cap, until the probe's own retry time" do
    retry_at = now + 20.minutes

    decision = decide(result(:failed, retry_at: retry_at))

    expect(decision).to be_hold
    expect(decision.retry_at).to eq(retry_at)
  end

  it "polls on its own interval when the probe names no time, and never faster than the minimum" do
    expect(decide(result(:failed)).retry_at).to eq(now + described_class::POLL_INTERVAL)
    expect(decide(result(:failed, retry_at: now - 1.hour)).retry_at).to eq(now + described_class::MIN_POLL_INTERVAL)
  end

  it "never holds past the cap: the retry time is clamped to the deadline" do
    deadline = started_at + RepairLadder::WAIT_CAP

    expect(decide(result(:failed, retry_at: now + 1.day)).retry_at).to eq(deadline)
  end

  it "expires the wait once the cap has run out, however the probe answers" do
    old = now - RepairLadder::WAIT_CAP

    expect(decide(result(:failed), started: old)).to be_expire
    expect(decide(result(:unavailable), started: old)).to be_expire
    expect(decide(result(:failed), started: old)).to be_ended
  end

  it "holds on an unavailable probe inside the cap: not knowing is not a pass" do
    expect(decide(result(:unavailable))).to be_hold
  end
end
