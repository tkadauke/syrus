require "rails_helper"

RSpec.describe ProviderProbes::WorkerQueue do
  it "names the queue a worker of each OS serves" do
    expect(described_class.for("linux")).to eq("runs")
    expect(described_class.for("macos")).to eq("runs-macos-arm64")
  end

  it "is live only while a worker serves that queue" do
    allow(InstanceVersion).to receive(:worker_queue_live?).with("runs-macos-arm64").and_return(true)
    allow(InstanceVersion).to receive(:worker_queue_live?).with("runs").and_return(false)

    expect(described_class.live?("macos")).to be(true)
    expect(described_class.live?("linux")).to be(false)
  end
end
