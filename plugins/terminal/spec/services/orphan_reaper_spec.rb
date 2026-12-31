require "rails_helper"
require_relative "../support/terminal_fixtures"

RSpec.describe Terminal::OrphanReaper do
  include TerminalFixtures
  let(:user) { Factories.user }

  it "marks a started session whose relay never appeared as orphaned" do
    session = terminal_session(relay_started_at: 2.minutes.ago)

    described_class.run!

    expect(session.reload).to have_attributes(outcome: "orphaned", finished_at: be_present)
  end

  it "does not orphan a session delayed in its worker queue" do
    session = terminal_session(started_at: 2.hours.ago, relay_started_at: nil)

    described_class.run!

    expect(session.reload).to be_running
  end

  it "does not orphan a session when its relay is published during the sweep" do
    session = terminal_session(relay_started_at: 2.minutes.ago)
    publish = lambda do |event|
      session.update!(relay_address: "127.0.0.1:4444") if event.payload[:class_name] == Terminal::Session.name
    end

    ActiveSupport::Notifications.subscribed(publish, "instantiation.active_record") do
      described_class.run!
    end

    expect(session.reload.relay_address).to eq("127.0.0.1:4444")
    expect(session.reload).to be_running
  end

  it "marks sessions with unreachable relays as orphaned" do
    session = terminal_session(relay_started_at: 1.minute.ago, relay_address: "127.0.0.1:4444")
    allow(Socket).to receive(:tcp).and_call_original
    allow(Socket).to receive(:tcp).with("127.0.0.1", 4444, any_args).and_raise(Errno::ECONNREFUSED)

    described_class.run!

    expect(session.reload).to have_attributes(outcome: "orphaned", finished_at: be_present)
  end

  it "keeps reachable and recently-started sessions running" do
    reachable = terminal_session(relay_started_at: 1.minute.ago, relay_address: "127.0.0.1:4444")
    starting = terminal_session(relay_started_at: 30.seconds.ago)
    socket = instance_double(Socket, close: nil)
    allow(Socket).to receive(:tcp).and_call_original
    allow(Socket).to receive(:tcp).with("127.0.0.1", 4444, any_args).and_yield(socket)

    described_class.run!

    expect(reachable.reload).to be_running
    expect(starting.reload).to be_running
  end
end
