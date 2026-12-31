require "rails_helper"

RSpec.describe Throughput::Engine do
  it "is registered and enabled by default" do
    manifest = Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "throughput" }

    expect(manifest).to be_present
    expect(manifest.enabled?).to be(true)
    expect(surface_implementations(:repo_page_tabs)).to include(Throughput::RepoPageTabs)
  end

  it "schedules repository snapshot refreshes through plugin callbacks" do
    manifest = Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "throughput" }

    expect(manifest.tick_interval).to eq(5.minutes)
    providers = Syrus::Plugin::Lifecycle.callback_providers_for(manifest)
    expect(providers.count(Throughput::Callbacks)).to eq(1)
  end

  # MetricsSampler registers via the manifest's `metrics do ... sampler
  # MetricsSampler end` DSL (Syrus::Host::PluginApi::Definition#metrics), not a
  # plugin-owned tick_interval/on_tick -- it samples on the shared
  # control-plane tick (SampleGlobalMetricsJob) like every other sampler.
  it "registers its landing throughput sampler only while enabled" do
    PluginRecord.find_or_create_by!(name: "throughput") { |record| record.enabled = true }
    Syrus::Host::Installer.sync!
    expect(Syrus::Metrics.samplers).to include(Throughput::MetricsSampler)

    PluginRecord.find_by!(name: "throughput").update!(enabled: false)
    Syrus::Host::Installer.sync!
    expect(Syrus::Metrics.samplers).not_to include(Throughput::MetricsSampler)

    PluginRecord.find_by!(name: "throughput").update!(enabled: true)
    Syrus::Host::Installer.sync!
    expect(Syrus::Metrics.samplers).to include(Throughput::MetricsSampler)
  end

  # Plugin metrics follow while_enabled semantics: a disabled plugin emits no
  # series at all. The declaration is a Syrus::Host::Installer while_enabled effect,
  # which is sync-on-read (see MetricsController#sync_plugin_declarations)
  # rather than reapplied on a timer, so the test drives that sync explicitly.
  it "declares its landing throughput metrics only while enabled" do
    PluginRecord.find_or_create_by!(name: "throughput") { |record| record.enabled = true }
    Syrus::Host::Installer.sync!
    expect(Syrus::Metrics.registry.declared?(:syrus_throughput_landing_units_total)).to be(true)
    expect(Syrus::Metrics.registry.declared?(:syrus_throughput_jobs_landed_total)).to be(true)

    PluginRecord.find_by!(name: "throughput").update!(enabled: false)
    Syrus::Host::Installer.sync!
    expect(Syrus::Metrics.registry.declared?(:syrus_throughput_landing_units_total)).to be(false)
    expect(Syrus::Metrics.registry.declared?(:syrus_throughput_jobs_landed_total)).to be(false)

    PluginRecord.find_by!(name: "throughput").update!(enabled: true)
    Syrus::Host::Installer.sync!
    expect(Syrus::Metrics.registry.declared?(:syrus_throughput_landing_units_total)).to be(true)
  end
end
