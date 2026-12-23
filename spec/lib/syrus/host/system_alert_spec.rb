require "rails_helper"

RSpec.describe Syrus::Host::SystemAlert do
  let(:now) { Time.utc(2026, 12, 23, 20, 0, 0) }

  def phrase(offset)
    described_class.relative_time(now + offset, now: now)[/>(.*)</, 1]
  end

  it "renders past times as how long something has been so" do
    expect(phrase(-20.seconds)).to eq("for less than a minute")
    expect(phrase(-35.minutes)).to eq("for 35 minutes")
    expect(phrase(-1.minute)).to eq("for 1 minute")
    expect(phrase(-60.minutes)).to eq("for 1h")
    expect(phrase(-(2.hours + 27.minutes))).to eq("for 2h 27m")
    expect(phrase(-(2.days + 3.hours + 10.minutes))).to eq("for 2d 3h")
  end

  it "renders future times with an 'in' prefix" do
    expect(phrase(12.minutes)).to eq("in 12 minutes")
    expect(phrase(3.hours + 5.minutes)).to eq("in 3h 5m")
  end

  it "keeps the exact instant in datetime and title without an ISO string in the text" do
    html = described_class.relative_time(now - 1.hour, now: now)
    expect(html).to include('datetime="2026-12-23T19:00:00Z"', 'title="2026-12-23T19:00:00Z"')
    expect(html[/>(.*)</, 1]).not_to match(/\d{4}-\d\d-\d\d/)
  end
end
