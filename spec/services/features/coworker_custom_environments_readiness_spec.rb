require "rails_helper"

RSpec.describe Features::CoworkerCustomEnvironmentsReadiness do
  subject(:readiness) { described_class.new }

  let(:healthy_check) { described_class::Check.new(key: "ok", healthy: true, message: "ready") }

  def check(key)
    readiness.call.fetch(:checks).index_by { |row| row.fetch(:key) }.fetch(key)
  end

  def stub_checks
    %i[plugins registry namespaces builder egress scanner standard_base worker queues retention].each do |name|
      allow(readiness).to receive(name).and_return(healthy_check)
    end
  end

  it "is healthy only when every deployment and worker prerequisite is healthy" do
    stub_checks
    expect(readiness.call).to include(healthy: true)

    allow(readiness).to receive(:scanner).and_return(
      described_class::Check.new(key: "scanner", healthy: false, message: "refresh scanners")
    )

    expect(readiness.call).to include(
      healthy: false,
      checks: include(hash_including(key: "scanner", healthy: false, message: "refresh scanners"))
    )
  end

  it "fails closed when a probe raises" do
    stub_checks
    allow(readiness).to receive(:worker).and_raise(ActiveRecord::StatementInvalid, "rolling deploy")

    expect(readiness.call).to eq(
      healthy: false,
      checks: [ { key: "readiness", healthy: false, message: "Readiness could not be determined." } ]
    )
  end

  it "accepts the standard confined-worker profile with non-executable scratch" do
    InstanceVersion.create!(
      hostname: "worker-a", role: "worker", version: "test", started_at: 1.minute.ago,
      last_heartbeat_at: Time.current,
      capabilities: { "runtime" => [ "confined_coworker" ] },
      capability_diagnostics: {
        "runtime_image" => {
          "registry_access" => "ok", "cache_integrity" => "ok", "base_abi_compatible" => true,
          "termination_support" => true, "scratch_executable" => false, "confinement" => true
        }
      }
    )

    expect(check("worker")).to include(key: "worker", healthy: true)
  end

  it "rejects executable scratch even when the other worker probes pass" do
    InstanceVersion.create!(
      hostname: "worker-b", role: "worker", version: "test", started_at: 1.minute.ago,
      last_heartbeat_at: Time.current,
      capabilities: { "runtime" => [ "confined_coworker" ] },
      capability_diagnostics: {
        "runtime_image" => {
          "registry_access" => "ok", "cache_integrity" => "ok", "base_abi_compatible" => true,
          "termination_support" => true, "scratch_executable" => true, "confinement" => true
        }
      }
    )

    expect(check("worker")).to include(key: "worker", healthy: false)
  end

  it "checks plugin, registry, namespace, builder, egress, scanner, queue, and retention inputs" do
    manifests = described_class::REQUIRED_PLUGINS.map { |name| double(name:, enabled?: true) }
    allow(Syrus::PluginRegistry).to receive(:all_plugins).and_return(manifests)
    health = Syrus::PluginRegistry.health
    allow(Syrus::PluginRegistry).to receive(:health).and_return(health)
    allow(health).to receive(:healthy?).and_return(true)
    registry = RuntimeImages::OciRegistry::Configuration
    env = registry::ROLES.to_h { |role| [ "#{registry::ENV_PREFIX}#{role.upcase}_PASSWORD", "test" ] }
    configuration = registry.from_env(env.merge("#{registry::ENV_PREFIX}URL" => "https://registry.example.test"))
    allow(RuntimeImages::OciRegistry::Configuration).to receive(:from_env).and_return(configuration)
    RuntimeImageNamespace.create!(name: "standard", owner_kind: "syrus_base", owner_ref: "coworker-base", provider_key: "oci")
    allow(RuntimeImages::Builds).to receive(:builder_available?).and_return(true)
    allow(RuntimeImages::Builds::Config).to receive(:worker_confined?).and_return(true)
    RuntimeImageBuildNetworkRule.create!(source_class: "source_host", host: "github.com", enabled: true)
    allow(RuntimeImageScanEvidence).to receive(:maximum).and_call_original
    allow(RuntimeImageScanEvidence).to receive(:maximum).with(:scanned_at).and_return(Time.current)
    allow(InstanceVersion).to receive(:worker_queue_live?).and_return(true)
    retention = RetentionPolicySetting.new(retention_seconds: 1.day.to_i)
    allow(RetentionPolicySetting).to receive(:for).and_return(retention)

    checks = readiness.call.fetch(:checks)
    %w[plugins registry namespaces builder egress scanner queues retention].each do |key|
      expect(checks).to include(hash_including(key:, healthy: true))
    end
  end

  it "rejects an enabled required plugin that is unhealthy" do
    manifests = described_class::REQUIRED_PLUGINS.map { |name| double(name:, enabled?: true) }
    allow(Syrus::PluginRegistry).to receive(:all_plugins).and_return(manifests)
    health = Syrus::PluginRegistry.health
    allow(Syrus::PluginRegistry).to receive(:health).and_return(health)
    allow(health).to receive(:healthy?) { |name| name != "container_execution" }

    expect(check("plugins")).to include(key: "plugins", healthy: false)
  end

  it "rejects a removed required plugin even when its enabled database record remains" do
    PluginRecord.where(name: described_class::REQUIRED_PLUGINS).update_all(enabled: true)
    expect(PluginRecord.where(name: described_class::REQUIRED_PLUGINS, enabled: true).pluck(:name))
      .to match_array(described_class::REQUIRED_PLUGINS)
    allow(Syrus::PluginRegistry).to receive(:all_plugins).and_return([
      double(name: "coworkers", enabled?: true)
    ])
    health = Syrus::PluginRegistry.health
    allow(Syrus::PluginRegistry).to receive(:health).and_return(health)
    allow(health).to receive(:healthy?).and_return(true)

    result = check("plugins")

    expect(result).to include(key: "plugins", healthy: false)
    expect(result.fetch(:message)).to include("install: container_execution")
  end

  it "requires at least one enabled build egress rule" do
    RuntimeImageBuildNetworkRule.create!(source_class: "source_host", host: "github.com", enabled: false)

    expect(check("egress")).to include(key: "egress", healthy: false)

    RuntimeImageBuildNetworkRule.first!.update!(enabled: true)

    expect(check("egress")).to include(key: "egress", healthy: true)
  end

  it "requires a valid definition and an active standard base for every platform" do
    allow(RuntimeImages::CoworkerBase).to receive_messages(validate: [], platforms: %w[linux/amd64 linux/arm64])
    releases = RuntimeImages::BaseReleases.new
    allow(RuntimeImages::BaseReleases).to receive(:new).and_return(releases)
    missing = nil
    allow(releases).to receive(:launch_state) do |platform:|
      state = platform == missing ? :no_active_base : :ready
      RuntimeImages::BaseReleases::LaunchState.new(state:, release: nil, message: nil)
    end

    expect(check("standard_base")).to include(healthy: true)
    RuntimeImages::CoworkerBase.platforms.each do |platform|
      missing = platform
      expect(check("standard_base")).to include(healthy: false), "Missing #{platform} must block readiness"
    end
  end
end
