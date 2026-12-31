require "rails_helper"

# spec/support/app_events.rb: examples run with app events silenced unless
# they ask for them with :app_events, and before_all builds a group's shared
# records the same way its examples run.
RSpec.describe "Spec harness app events" do
  describe "an example that does not ask for them" do
    let_it_be(:silenced_while_built) { AppEvents.silenced? }

    it "runs with app events silenced" do
      expect(AppEvents.silenced?).to be(true)
    end

    it "built its shared records with them silenced" do
      expect(silenced_while_built).to be(true)
    end
  end

  describe "an example that asks for them", :app_events do
    let_it_be(:silenced_while_built) { AppEvents.silenced? }

    it "runs with app events sent" do
      expect(AppEvents.silenced?).to be(false)
    end

    it "built its shared records with them sent" do
      expect(silenced_while_built).to be(false)
    end

    it "sends a broadcast a change makes" do
      user = Factories.user
      streams = []
      subscriber = ->(*, payload) { streams << payload[:broadcasting] }

      ActiveSupport::Notifications.subscribed(subscriber, "broadcast.action_cable") do
        AppEvents.broadcast(user: user, type: "job.updated", resource: "job", id: 1)
      end

      expect(streams).to eq([ AppUserChannel.broadcasting_for(user) ])
    end
  end
end
