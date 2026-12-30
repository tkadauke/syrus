require "rails_helper"

RSpec.describe Monitors::BrowserProbe do
  it "advertises the browser runtime when the worker image's chromium runs" do
    expect(described_class.capability_probes(env: {})).to include(
      a_hash_including(dimension: "runtime", token: "browser", command: [ "/opt/syrus-browser/chromium", "--version" ])
    )
  end

  it "takes the browser from MONITORS_BROWSER_PATH when set" do
    probe = described_class.capability_probes(env: { "MONITORS_BROWSER_PATH" => "/custom/chrome" }).find { |entry| entry[:token] == "browser" }

    expect(probe[:command]).to eq([ "/custom/chrome", "--version" ])
  end

  it "is declared by the plugin and picked up by worker capability detection" do
    manifest = Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "monitors" }

    expect(manifest.declarations[:worker_capability_probe]).to include(a_hash_including(dimension: "runtime", token: "browser", probe: "Monitors::BrowserProbe"))
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:worker_capability_probe).and_return([ described_class ])
    allow(WorkerCapabilities).to receive(:command_result) { |command| WorkerCapabilities::CommandResult.new(success: command.first == "/opt/syrus-browser/chromium", output: "", status: "available") }
    WorkerCapabilities.reset_detection_cache!

    expect(WorkerCapabilities.current.fetch(:capabilities)["runtime"]).to include("browser")
  ensure
    WorkerCapabilities.reset_detection_cache!
  end
end
