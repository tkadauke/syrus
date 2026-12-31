require "rails_helper"

RSpec.describe Syrus::PluginRegistry, :reset_plugin_registry do
  around do |example|
    described_class.reset!
    Syrus::Plugin::Family.reset!
    Syrus::Plugin::Family.define(:ecosystem) do
      shape :facet
      capability :detect_prepare, composition: :collect, absent: [], tier: :stable, context: "PrepareContext"
      capability :resolve, composition: :keyed, absent: "raises", tier: :stable, context: "ResolveContext"
    end
    begin
      example.run
    ensure
      described_class.reset!
      Syrus::Plugin::Family.restore_built_ins!
    end
  end

  def declaration(provider)
    Syrus::Plugin::FamilyDeclaration.build(family: :ecosystem, provider:, implements: %i[detect_prepare])
  end

  def declare_release_posture(definition)
    definition.default_enabled true
    definition.disableable true
    definition.experimental false
    definition.requires_syrus nil
  end

  it "keeps family class names in the manifest DSL without resolving them" do
    definition = Syrus::PluginApi::Definition.new(name: "kotlin", namespace: Module.new, lib_dir: __dir__)
    declare_release_posture(definition)
    definition.provides ecosystem: "LazyFamilySpec::Kotlin", implements: %i[detect_prepare]

    expect(definition.manifest_arguments.fetch(:family_provides).first).to have_attributes(
      family: :ecosystem, provider: "LazyFamilySpec::Kotlin", implements: %i[detect_prepare]
    )
    expect(Object.const_defined?(:LazyFamilySpec)).to be(false)
  end

  it "records keyed selectors in the manifest DSL without resolving providers" do
    definition = Syrus::PluginApi::Definition.new(name: "resolver", namespace: Module.new, lib_dir: __dir__)
    declare_release_posture(definition)
    definition.provides ecosystem: "LazyFamilySpec::Resolver", key: :ruby, implements: %i[resolve]

    expect(definition.manifest_arguments.fetch(:family_provides).first).to have_attributes(
      family: :ecosystem, provider: "LazyFamilySpec::Resolver", key: :ruby, implements: %i[resolve]
    )
    expect(Object.const_defined?(:LazyFamilySpec)).to be(false)
  end

  it "preserves key as a legacy provides entry outside family declarations" do
    definition = Syrus::PluginApi::Definition.new(name: "legacy", namespace: Module.new, lib_dir: __dir__)
    definition.provides key: "Legacy::Provider"

    expect(definition.provides).to eq(key: "Legacy::Provider")
  end

  it "orders multiple conforming classes by plugin priority" do
    namespace = Object.const_set(:LazyFamilySpec, Module.new)
    %i[Early Late Second].each do |name|
      namespace.const_set(name, Class.new do
        def self.key = :provider
        def self.display_name = "Provider"
        def self.detect_prepare(context) = context
      end)
    end
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "late", version: "1", prepare_priority: 20,
      family_provides: [ declaration("LazyFamilySpec::Late"), declaration("LazyFamilySpec::Second") ])
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "early", version: "1", prepare_priority: 10,
      family_provides: [ declaration("LazyFamilySpec::Early") ])

    providers = described_class.capability_providers(:ecosystem, :detect_prepare)
    expect(providers.map(&:provider_name)).to eq(%w[LazyFamilySpec::Early LazyFamilySpec::Late LazyFamilySpec::Second])
    expect(described_class.capability_catalog(:ecosystem).map { |entry| entry[:provider] }).to eq(providers.map(&:provider_name))
  ensure
    Object.send(:remove_const, :LazyFamilySpec) if Object.const_defined?(:LazyFamilySpec)
  end

  it "resolves plugin availability once when building the whole catalog" do
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "provider", version: "1", family_provides: [ declaration("LazyFamilySpec::Provider") ])
    # Disable cross-request caching so repeated enablement reads are visible.
    described_class.with_plugin_record_cache_ttl(0) do
      reads = lambda do
        queries = []
        listener = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/\bFROM [`"]?plugin_records\b/i) }
        ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { described_class.capability_catalog }
        queries.size
      end

      baseline = reads.call
      expect(baseline).to be_positive
      5.times do |index|
        Syrus::Plugin::Family.define(:"extra_#{index}") do
          shape :facet
          capability :items, composition: :collect, absent: [], tier: :provisional, context: Object
        end
      end
      expect(reads.call).to eq(baseline)
    end
  end

  it "selects keyed providers from conforming manifest declarations" do
    namespace = Object.const_set(:LazyFamilySpec, Module.new)
    namespace.const_set(:Resolver, Class.new do
      def self.key = :ruby
      def self.display_name = "Resolver"
      def self.resolve(context) = context
    end)
    keyed = Syrus::Plugin::FamilyDeclaration.build(
      family: :ecosystem, provider: "LazyFamilySpec::Resolver", key: :ruby, implements: %i[resolve]
    )
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "resolver", version: "1", family_provides: [ keyed ])

    provider = described_class.capability_providers(:ecosystem, :resolve).sole
    expect(provider.key).to eq(:ruby)
  ensure
    Object.send(:remove_const, :LazyFamilySpec) if Object.const_defined?(:LazyFamilySpec)
  end

  it "loads a provider only when invoked and never returns a disabled plugin" do
    namespace = Object.const_set(:LazyFamilySpec, Module.new)
    namespace.const_set(:Enabled, Class.new do
      def self.key = :enabled
      def self.display_name = "Enabled"
      def self.detect_prepare(context) = context
    end)
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "enabled", version: "1", family_provides: [ declaration("LazyFamilySpec::Enabled") ])
    described_class.register(disableable: true, experimental: false, requires_syrus: nil, name: "disabled", version: "1", default_enabled: false,
      family_provides: [ declaration("LazyFamilySpec::Disabled") ])

    providers = described_class.capability_providers(:ecosystem, :detect_prepare)
    expect(providers.map(&:plugin_name)).to eq([ "enabled" ])
    expect(providers.first.invoke { |provider| provider }).to eq(LazyFamilySpec::Enabled)
  ensure
    Object.send(:remove_const, :LazyFamilySpec) if Object.const_defined?(:LazyFamilySpec)
  end

  # The same enablement rule as providers_for (formal/SyrusModel/EnablementRead.lean):
  # a read error never switches on a plugin the operator disabled.
  it "raises instead of offering a disabled plugin's capability when enablement cannot be read" do
    namespace = Object.const_set(:LazyFamilySpec, Module.new)
    %i[Enabled Disabled].each do |name|
      namespace.const_set(name, Class.new do
        def self.key = :provider
        def self.display_name = "Provider"
        def self.detect_prepare(context) = context
      end)
    end
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "enabled", version: "1", family_provides: [ declaration("LazyFamilySpec::Enabled") ])
    described_class.register(disableable: true, experimental: false, requires_syrus: nil, name: "disabled", version: "1", default_enabled: false,
      family_provides: [ declaration("LazyFamilySpec::Disabled") ])
    allow(described_class).to receive(:enablement_retry_sleep)
    allow(PluginRecord).to receive(:all).and_raise(ActiveRecord::ConnectionNotEstablished)
    # register cached the records it just wrote; without this the lookup can
    # answer from that cache and never reach the failing read under test.
    described_class.clear_plugin_record_cache!

    expect { described_class.capability_providers(:ecosystem, :detect_prepare) }
      .to raise_error(described_class::EnablementUnavailable)
    expect { described_class.capability_catalog }.to raise_error(described_class::EnablementUnavailable)
  ensure
    Object.send(:remove_const, :LazyFamilySpec) if Object.const_defined?(:LazyFamilySpec)
  end

  it "attributes family implementations to their declaring plugin at invocation time" do
    namespace = Object.const_set(:AttributionFamilySpec, Module.new)
    implementation = namespace.const_set(:Provider, Class.new do
      def self.key = :attributed
      def self.display_name = "Attributed"
      def self.detect_prepare(context) = context
    end)
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "attributed", version: "1",
      family_provides: [ declaration("AttributionFamilySpec::Provider") ])

    expect(described_class.plugin_name_for(implementation)).to eq("attributed")
  ensure
    Object.send(:remove_const, :AttributionFamilySpec) if Object.const_defined?(:AttributionFamilySpec)
  end

  it "reports missing capabilities and withholds only the non-conforming family" do
    namespace = Object.const_set(:ConformanceFamilySpec, Module.new)
    namespace.const_set(:Missing, Class.new do
      def self.key = :missing
      def self.display_name = "Missing"
    end)
    legacy = Class.new { include Syrus::Plugin::Callbacks }
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "missing", version: "1", provides: { callbacks: legacy },
      family_provides: [ declaration("ConformanceFamilySpec::Missing") ])

    expect(described_class.health.status("missing")).to have_attributes(
      state: :non_conforming,
      reasons: include("ConformanceFamilySpec::Missing does not define required method detect_prepare")
    )
    expect(described_class.capability_providers(:ecosystem, :detect_prepare)).to be_empty
    expect(described_class.providers_for(:callbacks)).to include(legacy)
  ensure
    Object.send(:remove_const, :ConformanceFamilySpec) if Object.const_defined?(:ConformanceFamilySpec)
  end

  it "keeps a non-conforming plugin's plugin-hosted contributions, like its other registrations" do
    namespace = Object.const_set(:ConformanceFamilySpec, Module.new)
    namespace.const_set(:Missing, Class.new do
      def self.key = :missing
      def self.display_name = "Missing"
    end)
    contribution = Class.new
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "host_plugin", version: "1", hosts: [ :thing ])
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "missing", version: "1", provides: { "host_plugin:thing" => contribution },
      family_provides: [ declaration("ConformanceFamilySpec::Missing") ])

    expect(described_class.health.status("missing").state).to eq(:non_conforming)
    expect(described_class.providers_with_owner_for("host_plugin:thing")).to eq([ [ "missing", contribution ] ])
  ensure
    Object.send(:remove_const, :ConformanceFamilySpec) if Object.const_defined?(:ConformanceFamilySpec)
  end

  it "reports wrong signatures, missing required core, and unknown capabilities" do
    namespace = Object.const_set(:ConformanceVariantsSpec, Module.new)
    namespace.const_set(:WrongSignature, Class.new do
      def self.key = :wrong
      def self.display_name = "Wrong"
      def self.detect_prepare(context:) = context
    end)
    namespace.const_set(:MissingCore, Class.new do
      def self.detect_prepare(context) = context
    end)
    namespace.const_set(:Unknown, Class.new do
      def self.key = :unknown
      def self.display_name = "Unknown"
      def self.future_capability(context) = context
    end)
    unknown = Syrus::Plugin::FamilyDeclaration.new(
      family: :ecosystem, provider: "ConformanceVariantsSpec::Unknown", key: nil,
      implements: [ :future_capability ], provisional: []
    )
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "wrong-signature", version: "1",
      family_provides: [ declaration("ConformanceVariantsSpec::WrongSignature") ])
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "missing-core", version: "1",
      family_provides: [ declaration("ConformanceVariantsSpec::MissingCore") ])
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "unknown", version: "1", family_provides: [ unknown ])

    expect(described_class.health.status("wrong-signature").reasons.join)
      .to include("1 required and 0 optional positional argument(s), required keywords [], and optional keywords []")
    expect(described_class.health.status("missing-core").reasons).to include(
      "ConformanceVariantsSpec::MissingCore does not define required method key",
      "ConformanceVariantsSpec::MissingCore does not define required method display_name"
    )
    expect(described_class.health.status("unknown").reasons).to include(
      "ConformanceVariantsSpec::Unknown claims unknown ecosystem capability future_capability"
    )
  ensure
    Object.send(:remove_const, :ConformanceVariantsSpec) if Object.const_defined?(:ConformanceVariantsSpec)
  end

  it "accepts a conforming provider" do
    namespace = Object.const_set(:ConformingFamilySpec, Module.new)
    namespace.const_set(:Provider, Class.new do
      def self.key = :conforming
      def self.display_name = "Conforming"
      def self.detect_prepare(context) = context
    end)
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "conforming", version: "1",
      family_provides: [ declaration("ConformingFamilySpec::Provider") ])

    expect(described_class.health.status("conforming")).to be_ok
    expect(described_class.capability_providers(:ecosystem, :detect_prepare).map(&:plugin_name)).to eq([ "conforming" ])
  ensure
    Object.send(:remove_const, :ConformingFamilySpec) if Object.const_defined?(:ConformingFamilySpec)
  end

  it "does not load disabled providers while checking health" do
    described_class.register(disableable: true, experimental: false, requires_syrus: nil, name: "disabled", version: "1", default_enabled: false,
      family_provides: [ declaration("DisabledConformanceSpec::Provider") ])

    expect { described_class.health }.not_to change { Object.const_defined?(:DisabledConformanceSpec) }
    expect(described_class.health.status("disabled")).to be_ok
  end

  it "reports provider load errors without crashing health resolution" do
    described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "load-error", version: "1",
      family_provides: [ declaration("MissingConformanceSpec::Provider") ])

    expect { described_class.health }.not_to raise_error
    expect(described_class.health.status("load-error")).to have_attributes(
      state: :non_conforming,
      reasons: include(match(/could not load MissingConformanceSpec::Provider: NameError/))
    )
  end
  # Dispatch asks for a capability's providers several times a request. One
  # enablement view's answer is kept with that view; a registration, a
  # changed plugin record or an expired record snapshot makes a new view,
  # which works the answer out again.
  describe "capability providers across repeated lookups" do
    before do
      stub_const("Syrus::PluginRegistry::PLUGIN_RECORD_CACHE_TTL", 60.seconds)
      namespace = Object.const_set(:RepeatedLookupSpec, Module.new)
      %i[First Second].each do |name|
        namespace.const_set(name, Class.new do
          def self.key = :provider
          def self.display_name = "Provider"
          def self.detect_prepare(context) = context
        end)
      end
      register_provider("first", "RepeatedLookupSpec::First")
      # The lookups right after a write read the records afresh.
      2.times { look_up }
    end

    after { Object.send(:remove_const, :RepeatedLookupSpec) if Object.const_defined?(:RepeatedLookupSpec) }

    def register_provider(name, provider)
      described_class.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name:, version: "1", family_provides: [ declaration(provider) ])
    end

    def look_up = described_class.capability_providers(:ecosystem, :detect_prepare).map(&:provider_name)

    it "answers repeated lookups without building the providers again" do
      allow(Syrus::Plugin::CapabilityProvider).to receive(:new).and_call_original

      3.times { expect(look_up).to eq(%w[RepeatedLookupSpec::First]) }

      expect(Syrus::Plugin::CapabilityProvider).not_to have_received(:new)
    end

    it "hands out a plugin registered after an answer was kept" do
      register_provider("second", "RepeatedLookupSpec::Second")

      expect(look_up).to eq(%w[RepeatedLookupSpec::First RepeatedLookupSpec::Second])
    end

    it "drops a plugin disabled after an answer was kept" do
      PluginRecord.find_by!(name: "first").update!(enabled: false)

      expect(look_up).to be_empty
    end

    # update_columns runs no commit callback: a write from another process
    # reaches this one only through the expiring snapshot.
    it "drops a plugin another process disabled once the shared snapshot expires" do
      PluginRecord.find_by!(name: "first").update_columns(enabled: false)
      described_class.expire_plugin_records!

      expect(look_up).to be_empty
    end
  end
end
