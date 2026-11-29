require "rails_helper"

RSpec.describe IosSimulatorReapJob do
  include ActiveJob::TestHelper

  def worker(hostname, runtime:, heartbeat: Time.current)
    InstanceVersion.create!(hostname: hostname, role: "worker", version: "abc1234", started_at: 1.hour.ago,
      last_heartbeat_at: heartbeat, capabilities: { "os" => [ "macos" ], "runtime" => runtime })
  end

  it "sends the host leg to each live simulator host's own queue" do
    worker("mac-mini-a", runtime: [ "ios_simulator" ])
    worker("mac-mini-b", runtime: [ "ios_simulator" ], heartbeat: 1.hour.ago)
    worker("linux-a", runtime: [])

    described_class.perform_now

    expect(described_class).to have_been_enqueued.with("host").on_queue("worker-mac-mini-a").exactly(:once)
    expect(enqueued_jobs.map { |job| job[:queue] }).to eq([ "worker-mac-mini-a" ])
  end

  it "reaps this host's simulators in the host leg" do
    allow(IosSimulatorReaper).to receive(:call).and_return(IosSimulatorReaper::Result.new(status: "idle", shut_down: []))

    described_class.perform_now("host")

    expect(IosSimulatorReaper).to have_received(:call)
  end

  it "is scheduled" do
    entry = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).values
      .flat_map { |value| value.is_a?(Hash) ? [ value, *value.values.select { |nested| nested.is_a?(Hash) } ] : [] }
      .find { |task| task["class"] == described_class.name }

    expect(entry).to include("schedule" => "every 10 minutes")
  end
end
