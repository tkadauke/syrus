require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"

RSpec.describe MonitorsChannel, :monitors, type: :channel do
  let(:user) { Factories.user }
  let(:monitor) { create_monitor_with_version }

  before do
    PluginRecord.find_or_create_by!(name: "monitors").update!(enabled: true, disableable: true)
    stub_connection current_user: user
  end

  it "streams every run executing now when no run is named" do
    subscribe

    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_from(Monitors::LiveEvents::IN_FLIGHT_STREAM)
  end

  it "streams one run's progress when it is named" do
    run = create_run(monitor, state: "running")

    subscribe(run_id: run.id)

    expect(subscription).to have_stream_from(Monitors::LiveEvents.run_stream(run.id))
  end

  it "rejects a run that does not exist" do
    subscribe(run_id: 0)

    expect(subscription).to be_rejected
  end

  it "rejects while the plugin is disabled" do
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)

    subscribe

    expect(subscription).to be_rejected
  end
end
