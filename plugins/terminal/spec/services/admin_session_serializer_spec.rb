require "rails_helper"
require_relative "../support/terminal_fixtures"

RSpec.describe Terminal::AdminSessionSerializer do
  include TerminalFixtures
  let(:user) { Factories.user }

  it "includes the base session fields plus admin-only fields, never the auth token" do
    session = terminal_session(relay_address: "10.0.0.5:41000", started_at: 90.seconds.ago)

    payload = described_class.render(session)

    expect(payload).to include(
      id: session.id,
      name: "Shell",
      relay_address: "10.0.0.5:41000",
      hostname: "10.0.0.5",
      state: "running",
      user: hash_including(id: user.id, email_address: user.email_address)
    )
    expect(payload[:age_s]).to be >= 90
    expect(payload).not_to have_key(:auth_token)
  end

  it "reports state finished and a bounded age for a finished session" do
    session = terminal_session(started_at: 2.hours.ago, finished_at: 1.hour.ago, outcome: "exited")

    payload = described_class.render(session)

    expect(payload[:state]).to eq("finished")
    expect(payload[:age_s]).to be_within(2).of(1.hour.to_i)
  end

  it "degrades to error_serializing instead of raising when a field blows up" do
    session = Terminal::Session.select(:id).find(terminal_session.id)

    payload = described_class.render(session)

    expect(payload).to include(id: session.id, error_serializing: a_string_including(ActiveModel::MissingAttributeError.name))
    expect(payload).not_to have_key(:auth_token)
  end
end
