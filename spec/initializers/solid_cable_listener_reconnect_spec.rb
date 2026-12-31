require "rails_helper"
require "action_cable/subscription_adapter/solid_cable"

# Regression: a MySQL restart longer than one immediate retry killed the
# Solid Cable listener thread for good, silently freezing every live update
# in the web process until it was restarted.
RSpec.describe SolidCableListenerReconnect do
  let(:listener_class) { ActionCable::SubscriptionAdapter::SolidCable::Listener }

  it "is installed on the Solid Cable listener" do
    expect(listener_class.ancestors).to include(described_class)
  end

  it "keeps reconnecting far past the gem's single default attempt" do
    started = Queue.new
    failures = 20
    attempts = 0
    delays = []
    # Simulate a prolonged database outage without polling the cable database.
    # The test database has no solid_cable_messages table.
    stub_const("SolidCable::Message", Class.new do
      def self.maximum(*) = nil
    end)
    listener = Class.new(listener_class) do
      define_method(:listen) do
        started << Thread.current if attempts.zero?
        attempts += 1
        raise ActiveRecord::ConnectionNotEstablished if attempts <= failures
        :connected
      end

      define_method(:sleep) { |seconds| delays << seconds }
    end

    listener.new(nil, nil)
    thread = started.pop(timeout: 60)
    expect(thread).to be_present, "Cable listener never attempted to connect"
    expect(thread.join(60)).to be_present, "Cable listener never recovered"
    expect(thread.value).to eq(:connected)
    expect(delays.size).to eq(failures)
    expect(delays).to all(be_between(1, described_class::MAX_RECONNECT_DELAY))
  ensure
    thread&.kill&.join
  end

  it "backs off to a capped delay" do
    expect((1..8).map { |attempt| described_class.delay_for(attempt) }).to eq([ 1, 2, 4, 8, 16, 30, 30, 30 ])
  end
end
