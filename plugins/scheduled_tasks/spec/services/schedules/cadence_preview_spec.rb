require "rails_helper"
require_relative "../../support/cadence_client"

RSpec.describe ScheduledTasks::Schedules::CadencePreview do
  include ScheduledTasksCadenceClient

  let(:user) { Factories.user }

  it "returns the deterministic result directly when it is already valid" do
    result = described_class.call(input: "0 9 * * 1", user: user)

    expect(result).to be_valid
    expect(result.source).to eq("cron")
  end

  it "does not consult the LLM when a cron-shaped expression is deterministically invalid" do
    stub_cadence_client { raise "unexpected scheduling assistant request" }

    result = described_class.call(input: "*/30 * * * *", user: user)

    expect(result).not_to be_valid
  end

  it "does not consult the LLM when structured_intent was already supplied" do
    stub_cadence_client { raise "unexpected scheduling assistant request" }

    result = described_class.call(input: "modays at 9", structured_intent: { frequency: "bogus" }, user: user)

    expect(result).not_to be_valid
  end

  it "falls back to the LLM for natural text that deterministic parsing rejects, then validates deterministically" do
    fallback_intent = { frequency: "WEEKLY", day: "monday", hour: 9, minute: 0 }
    stub_cadence_client { fallback_intent.merge(confidence: "high", ambiguous: false) }

    result = described_class.call(input: "moday at 9am in tjhe mornin", user: user)

    expect(result).to be_valid
    expect(result.explanation).to eq("Every Monday at 9:00 AM Etc/UTC")
    expect(result.source).to eq("structured_intent")
    expect(result.structured_intent).to include(fallback_intent)
  end

  it "returns the original deterministic error when the LLM fallback is unusable" do
    stub_cadence_client { { confidence: "low", ambiguous: true } }

    result = described_class.call(input: "moday at 9am in tjhe mornin", user: user)

    expect(result).not_to be_valid
    original = ScheduledTasks::Schedules::RecurringSchedule.preview(input: "moday at 9am in tjhe mornin")
    expect(result.errors).to eq(original.errors)
  end

  it "fails closed when the LLM produces malformed structured intent instead of saving a bogus schedule" do
    stub_cadence_client { { frequency: "weekly", hour: "noon", confidence: "high", ambiguous: false } }

    result = described_class.call(input: "moday at 9am in tjhe mornin", user: user)

    expect(result).not_to be_valid
    malformed = ScheduledTasks::Schedules::RecurringSchedule.preview(input: "x", structured_intent: { frequency: "weekly", hour: "noon" })
    expect(result.errors).to eq(malformed.errors)
    expect(result.expression).to be_nil
  end
end
