require "rails_helper"
require_relative "../support/terminal_fixtures"

RSpec.describe Terminal::KillSession do
  include TerminalFixtures
  let(:user) { Factories.user }

  it "marks a running session finished with outcome killed" do
    session = terminal_session

    described_class.call(session)

    expect(session.outcome).to eq("killed")
    expect(session.finished_at).to be_present
    expect(session.running?).to eq(false)
  end

  it "is a no-op for an already-finished session" do
    finished_at = 1.hour.ago
    session = terminal_session(finished_at: finished_at, outcome: "exited")

    described_class.call(session)

    expect(session.outcome).to eq("exited")
    expect(session.finished_at).to be_within(1.second).of(finished_at)
  end

  it "returns the session" do
    session = terminal_session

    expect(described_class.call(session)).to eq(session)
  end
end
