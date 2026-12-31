require "rails_helper"
require_relative "../support/terminal_fixtures"

RSpec.describe Terminal::OrphanReaperJob, type: :job do
  include TerminalFixtures
  include ActiveJob::TestHelper

  it "runs orphan cleanup on the plugin queue" do
    session = terminal_session(user: Factories.user, relay_started_at: 2.minutes.ago)

    expect { described_class.perform_later }.to have_enqueued_job(described_class).on_queue("plugin_terminal")
    described_class.perform_now

    expect(session.reload).to have_attributes(outcome: "orphaned", finished_at: be_present)
  end
end
