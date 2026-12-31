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

  describe "an example that reads them without asking" do
    let(:user) { Factories.user }
    let(:stream) { AppUserChannel.broadcasting_for(user) }

    def broadcast = AppEvents.broadcast(user: user, type: "job.updated", resource: "job", id: 1)

    it "gets the broadcasts made after it looks at the test adapter" do
      seen = ActionCable.server.pubsub.broadcasts(stream).size

      broadcast

      expect(ActionCable.server.pubsub.broadcasts(stream).drop(seen).map { |message| JSON.parse(message) })
        .to contain_exactly(include("type" => "job.updated", "resource" => "job", "id" => 1))
    end

    it "gets the broadcasts made while it subscribes to ActionCable's instrumentation" do
      streams = []
      subscriber = ->(*, payload) { streams << payload[:broadcasting] }

      ActiveSupport::Notifications.subscribed(subscriber, "broadcast.action_cable") { broadcast }

      expect(streams).to eq([ stream ])
    end

    it "sends a broadcast to a double on ActionCable.server" do
      allow(ActionCable.server).to receive(:broadcast)

      broadcast

      expect(ActionCable.server).to have_received(:broadcast).with(stream, include("type" => "job.updated"))
    end

    it "sends a broadcast to a double on AppUserChannel" do
      allow(AppUserChannel).to receive(:broadcast_to)

      broadcast

      expect(AppUserChannel).to have_received(:broadcast_to).with(user, include("type" => "job.updated"))
    end

    it "reaches a double on AppEvents from the Job rollup" do
      job = Factories.job_record
      allow(AppEvents).to receive(:broadcast)

      App::JobRollupBroadcasts.job_updated(job, changed: "state")

      expect(AppEvents).to have_received(:broadcast).with(include(type: "job.updated", resource: "job", id: job.id))
    end
  end

  describe "an example that silences them itself" do
    it "stays silenced while it reads them" do
      user = Factories.user
      streams = []
      subscriber = ->(*, payload) { streams << payload[:broadcasting] }
      allow(ActionCable.server).to receive(:broadcast).and_call_original
      AppEvents.silenced = true

      ActiveSupport::Notifications.subscribed(subscriber, "broadcast.action_cable") do
        AppEvents.broadcast(user: user, type: "job.updated", resource: "job", id: 1)
      end

      expect(streams).to be_empty
      expect(ActionCable.server).not_to have_received(:broadcast)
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
