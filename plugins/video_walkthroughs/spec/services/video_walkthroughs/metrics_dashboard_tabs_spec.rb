require "rails_helper"

RSpec.describe VideoWalkthroughs::MetricsDashboardTabs do
  let(:manifest) { Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "video_walkthroughs" } }

  it "includes a labeled walkthrough tab and charts each exported metric" do
    tabs = described_class.metrics_dashboard_tabs
    tab = tabs.find { |entry| entry[:id] == "video_walkthroughs" }

    expect(tab).to be_present
    expect(tab[:label]).to be_present
    expect(tab[:panels]).to include(a_hash_including(key: "storage_bytes", metric: "syrus_video_walkthroughs_storage_bytes"))

    charted = tabs.flat_map { |entry| entry.fetch(:panels).pluck(:metric) }
    expect(manifest.metrics).to be_present
    manifest.metrics.each do |metric|
      expect(charted).to include(metric.fetch("name"))
    end
  end

  # A panel pointed at a metric name this plugin doesn't actually declare
  # would render permanently empty -- the recorder can only capture what
  # /metrics exposes.
  it "only charts metrics its own `metrics do ... end` block declares" do
    PluginRecord.find_or_initialize_by(name: "video_walkthroughs").update!(enabled: true)
    Syrus::Host::Installer.sync!

    described_class.metrics_dashboard_tabs.each do |tab|
      tab[:panels].each do |panel|
        expect(Syrus::Metrics.registry.declared?(panel[:metric].to_sym))
          .to be(true), "#{panel[:key]} points at #{panel[:metric]}, which is not a declared metric"
      end
    end
  end

  it "is registered under the metrics_dashboard:tab point" do
    expect(manifest.provides["metrics_dashboard:tab"]).to eq(described_class)
  end

  it "is discoverable through the hosted point once both plugins are enabled" do
    PluginRecord.find_or_initialize_by(name: "video_walkthroughs").update!(enabled: true)
    PluginRecord.find_or_initialize_by(name: "metrics_dashboard").update!(enabled: true)

    expect(Syrus::PluginRegistry.providers_for("metrics_dashboard:tab")).to include(described_class)
  end
end
