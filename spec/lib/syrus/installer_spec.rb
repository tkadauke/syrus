require "rails_helper"

RSpec.describe Syrus::Installer, :reset_plugin_registry do
  # Installers are defined once, where their code loads. Clearing them without
  # putting them back would leave the rest of the process with no installers at
  # all — every plugin contribution silently absent from that point on.
  around do |example|
    # Kind tables install their plugin-backed registries lazily. Materialize
    # them before taking the snapshot so an example that first touches one
    # cannot register it inside the cleared sandbox and then have teardown
    # discard that registration with the sandbox's probes.
    Workflow::TriggerKind.entries
    Step::Kind.entries
    Job::Kind.entries
    Problem::Kind.entries
    installers = described_class.snapshot
    Syrus::PluginRegistry.reset!
    described_class.clear_registrations!
    example.run
  ensure
    described_class.restore(installers)
    Syrus::PluginRegistry.restore(Syrus::PluginRegistry.boot_snapshot) if Syrus::PluginRegistry.boot_snapshot
  end

  it "runs a registered install on the next sync" do
    log = []
    described_class.define("probe") { |scope| scope.effect("x") { log << :installed; -> { log << :disposed } } }

    described_class.sync!

    expect(log).to eq([ :installed ])
  end

  it "moves the applied revision whenever installs are re-applied or disposed" do
    described_class.define("probe") { |_scope| nil }
    described_class.sync!
    applied = described_class.applied_revision

    described_class.sync!
    expect(described_class.applied_revision).to eq(applied)

    Syrus::PluginRegistry.bump_generation!
    described_class.sync!
    reapplied = described_class.applied_revision
    expect(reapplied).to be > applied

    described_class.reset!
    expect(described_class.applied_revision).to be > reapplied
  end

  it "does not re-run while the active plugin set is unchanged" do
    runs = 0
    described_class.define("probe") { |_scope| runs += 1; nil }

    3.times { described_class.sync! }

    expect(runs).to eq(1)
  end

  # Enabling or disabling a plugin bumps the generation, which is the whole
  # signal: what was installed is torn down and installed again from the new
  # state, rather than every reader re-deriving it.
  it "disposes and reinstalls when the plugin set moves" do
    log = []
    described_class.define("probe") { |scope| scope.effect("x") { log << :install; -> { log << :dispose } } }
    described_class.sync!

    Syrus::PluginRegistry.bump_generation!
    described_class.sync!

    expect(log).to eq([ :install, :dispose, :install ])
  end

  it "disposes experimental plugin effects when the instance opts out" do
    AppSetting.current.update!(beta_mode_enabled: true)
    Syrus::PluginRegistry.register(disableable: true, requires_syrus: nil, name: "experimental_effect_plugin", version: "1.0.0", experimental: true, default_enabled: false)
    PluginRecord.find_by!(name: "experimental_effect_plugin").update!(enabled: true)

    log = []
    described_class.define("experimental effect", plugin: "experimental_effect_plugin") do |scope|
      scope.effect("x") { log << :install; -> { log << :dispose } }
    end
    described_class.sync!

    AppSetting.current.update!(beta_mode_enabled: false)
    described_class.sync!

    expect(log).to eq([ :install, :dispose ])
  end

  it "replaces an installer registered under the same label rather than stacking it" do
    runs = []
    described_class.define("probe") { |_scope| runs << :first; nil }
    described_class.define("probe") { |_scope| runs << :second; nil }

    described_class.sync!

    expect(runs).to eq([ :second ])
    expect(described_class.defined_labels).to eq([ "probe" ])
  end

  # One plugin's broken install must not strand the installers after it, and
  # must not leave its own partial work in place.
  it "isolates and rolls back an install that raises" do
    log = []
    described_class.define("bad") do |scope|
      scope.effect("partial") { log << :partial; -> { log << :rolled_back } }
      raise "install failed"
    end
    described_class.define("good") { |scope| scope.effect("ok") { log << :good; nil } }

    expect { described_class.sync! }.not_to raise_error

    expect(log).to eq([ :partial, :rolled_back, :good ])
  end

  it "retries a failed install on the next sync without another plugin change" do
    available = false
    log = []

    described_class.define("flaky") do |_scope|
      raise "transient install failure" unless available

      log << :installed
    end

    described_class.sync!
    expect(log).to be_empty
    available = true
    described_class.sync!
    expect(log).to eq([ :installed ])
  end

  # A while_enabled effect is a contribution (a chat session rehydrator, a
  # credential probe, a chat extension) and follows the same rule as
  # providers_for: enabled is not enough, the plugin must also be healthy.
  describe "unhealthy plugins" do
    def effect_log_for(plugin)
      log = []
      described_class.define("#{plugin} effect", plugin: plugin) do |scope|
        scope.effect("x") { log << :install; -> { log << :dispose } }
      end
      described_class.sync!
      log
    end

    it "does not install a degraded plugin's while_enabled effects" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "effect_base", version: "1.0.0")
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "effect_dependent", version: "1.0.0", depends_on: [ "effect_base" ])
      PluginRecord.find_by!(name: "effect_base").update!(enabled: false)

      expect(effect_log_for("effect_dependent")).to eq([])
    end

    it "does not install the effects of a plugin that failed to load" do
      Syrus::PluginRegistry.record_load_failure(name: "effect_broken", state: :failed, message: "boot block raised")
      PluginRecord.find_or_create_by!(name: "effect_broken").update!(enabled: true)

      expect(effect_log_for("effect_broken")).to eq([])
    end

    it "installs a healthy enabled plugin's effects and disposes them when it turns degraded" do
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "effect_base", version: "1.0.0")
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "effect_dependent", version: "1.0.0", depends_on: [ "effect_base" ])
      log = effect_log_for("effect_dependent")

      PluginRecord.find_by!(name: "effect_base").update!(enabled: false)
      described_class.sync!

      expect(log).to eq([ :install, :dispose ])
    end
  end

  # An unreadable enablement answer must neither install every plugin's effects
  # (treating installed as enabled) nor tear the current ones down. It keeps
  # what is installed and lets the next sync try again (NY13).
  it "keeps installed effects while plugin enablement cannot be read, then resyncs" do
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "effect_plugin", version: "1.0.0")
    log = []
    described_class.define("effect", plugin: "effect_plugin") do |scope|
      scope.effect("x") { log << :install; -> { log << :dispose } }
    end
    described_class.sync!
    expect(log).to eq([ :install ])

    allow(Syrus::PluginRegistry).to receive(:all_plugins).and_raise(Syrus::PluginRegistry::EnablementUnavailable, "database unavailable")
    Syrus::PluginRegistry.bump_generation!
    expect(described_class.sync!).to be(false)
    expect(log).to eq([ :install ])

    allow(Syrus::PluginRegistry).to receive(:all_plugins).and_call_original
    expect(described_class.sync!).to be(true)
    expect(log).to eq([ :install, :dispose, :install ])
  end

  it "disposes everything on reset!" do
    log = []
    described_class.define("probe") { |scope| scope.effect("x") { -> { log << :disposed } } }
    described_class.sync!

    described_class.reset!

    expect(log).to eq([ :disposed ])
  end
end
