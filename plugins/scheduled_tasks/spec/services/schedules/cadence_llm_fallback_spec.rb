require "rails_helper"
require_relative "../../support/cadence_client"

RSpec.describe ScheduledTasks::Schedules::CadenceLlmFallback do
  include ScheduledTasksCadenceClient

  let(:user) { Factories.user(gemini_api_key: "AIza-test-key") }

  it "returns a usable structured intent for a confident high-quality response" do
    stub_cadence_client { { "frequency" => "weekly", "day" => "monday", "hour" => 9, "minute" => 0, "confidence" => "high", "ambiguous" => false } }

    result = described_class.call("moday at 9am in tjhe mornin", user: user)

    expect(result.usable?).to be(true)
    expect(result.structured_intent).to eq(
      frequency: "WEEKLY", day: "monday", month: nil, month_day: nil, hour: 9, minute: 0, confidence: "high", ambiguous: false
    )
  end

  it "is unusable when the model reports low confidence" do
    stub_cadence_client { { "frequency" => "weekly", "day" => "monday", "hour" => 9, "confidence" => "low", "ambiguous" => false } }

    result = described_class.call("something vague", user: user)

    expect(result.usable?).to be(false)
    expect(result.error).to be_present
  end

  it "is unusable when the model flags the request as ambiguous" do
    stub_cadence_client { { "frequency" => "weekly", "day" => "monday", "hour" => 9, "confidence" => "high", "ambiguous" => true } }

    result = described_class.call("sometime next week", user: user)

    expect(result.usable?).to be(false)
  end

  it "is unusable when the model cannot determine a frequency" do
    stub_cadence_client { { "frequency" => "unknown", "confidence" => "high", "ambiguous" => false } }

    result = described_class.call("whenever", user: user)

    expect(result.usable?).to be(false)
  end

  it "is unusable when the model omits an hour" do
    stub_cadence_client { { "frequency" => "daily", "confidence" => "high", "ambiguous" => false } }

    result = described_class.call("every day", user: user)

    expect(result.usable?).to be(false)
  end

  it "fails closed without making a request when the user has no Gemini key configured" do
    user_without_key = Factories.user

    result = described_class.call("moday at 9am", user: user_without_key)

    expect(result.usable?).to be(false)
    expect(result.error).to be_present
    expect(WebMock).not_to have_requested(:post, %r{generativelanguage\.googleapis\.com})
  end

  it "fails closed on blank input" do
    result = described_class.call("", user: user)

    expect(result.usable?).to be(false)
  end

  it "fails closed when the client raises a Gemini error" do
    stub_cadence_client { raise VideoWalkthroughs::Gemini::Client::RateLimited, "busy" }

    result = described_class.call("moday at 9am", user: user)

    expect(result.usable?).to be(false)
    expect(result.error).to include("busy")
  end
end
