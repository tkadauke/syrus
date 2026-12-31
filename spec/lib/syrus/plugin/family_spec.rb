require "rails_helper"

RSpec.describe Syrus::Plugin::Family do
  around do |example|
    described_class.reset!
    begin
      example.run
    ensure
      described_class.restore_built_ins!
    end
  end

  def define_family
    described_class.define(:ecosystem) do
      shape :facet
      capability :detect_prepare, composition: :collect, absent: [], tier: :stable, context: "PrepareContext", returns: Array
      capability :prompt_context, composition: :first_claim, absent: nil, tier: :provisional, context: "PromptContext"
    end
  end

  # Every providers_for lookup asks for the legacy mapping of its extension
  # point once per registered plugin. The answer is kept until the family
  # definitions change.
  describe ".legacy_mapping" do
    def define_mapped_family(name = :ecosystem, point = :spec_legacy_point)
      described_class.define(name) do
        shape :facet
        capability :detect_prepare, composition: :collect, absent: [], tier: :stable, context: "PrepareContext", returns: Array
        legacy point, capability: :detect_prepare, adapter: Object.new
      end
    end

    it "finds the family that maps a legacy point, from one lookup per change" do
      family = define_mapped_family

      mapping = described_class.legacy_mapping(:spec_legacy_point)

      expect(mapping.first).to equal(family)
      expect(mapping.last).to have_attributes(extension_point: :spec_legacy_point, capability: :detect_prepare)
      expect(described_class.legacy_mapping("spec_legacy_point")).to equal(mapping), "every lookup scanned the families again"
    end

    it "finds a mapping a family defined after an earlier lookup found none" do
      expect(described_class.legacy_mapping(:spec_legacy_point)).to be_nil

      family = define_mapped_family

      expect(described_class.legacy_mapping(:spec_legacy_point).first).to equal(family)
    end

    it "follows the definitions through a reset and a restored snapshot" do
      family = define_mapped_family
      snapshot = described_class.snapshot
      expect(described_class.legacy_mapping(:spec_legacy_point).first).to equal(family)

      described_class.reset!
      expect(described_class.legacy_mapping(:spec_legacy_point)).to be_nil

      described_class.restore_snapshot!(snapshot)
      expect(described_class.legacy_mapping(:spec_legacy_point).first).to equal(family)
    end

    it "still refuses a point two families claim" do
      define_mapped_family(:ecosystem)
      define_mapped_family(:other_ecosystem)

      expect { described_class.legacy_mapping(:spec_legacy_point) }.to raise_error(ArgumentError, /claimed by multiple families/)
    end
  end

  it "records shape, required core, and capability contracts" do
    family = define_family
    expect(family.required_core).to eq(%i[key display_name])
    expect(family.capabilities.fetch(:detect_prepare)).to have_attributes(
      composition: :collect, absent: [], tier: :stable, context: "PrepareContext",
      method_contract: have_attributes(required_positionals: 1, required_keywords: [], optional_keywords: []),
      return_contract: have_attributes(description: "Array")
    )
    expect(family.core_method_contract(:key)).to have_attributes(required_positionals: 0)
  end

  it "rejects missing shapes, duplicate capabilities, and unsupported contract values" do
    expect { described_class.define(:empty) { capability :x, composition: :collect, absent: [], tier: :stable, context: Object } }
      .to raise_error(ArgumentError)
    expect do
      described_class.define(:bad) { shape :facet; capability :x, composition: :merge, absent: nil, tier: :stable, context: Object }
    end.to raise_error(ArgumentError)
    expect do
      described_class.define(:duplicates) do
        shape :facet
        capability :x, composition: :collect, absent: [], tier: :stable, context: Object
        capability :x, composition: :collect, absent: [], tier: :stable, context: Object
      end
    end.to raise_error(ArgumentError)
    expect do
      described_class.define(:missing_context) do
        shape :facet
        capability :x, composition: :collect, absent: [], tier: :stable, context: nil
      end
    end.to raise_error(ArgumentError)

    define_family
    expect { define_family }.to raise_error(ArgumentError)
  end

  it "validates known capabilities, tiers, and duplicates at declaration time" do
    define_family
    expect do
      Syrus::Plugin::FamilyDeclaration.build(family: :ecosystem, provider: "Kotlin::Ecosystem", implements: %i[missing])
    end.to raise_error(ArgumentError)
    expect do
      Syrus::Plugin::FamilyDeclaration.build(family: :ecosystem, provider: "Kotlin::Ecosystem", implements: %i[prompt_context])
    end.to raise_error(ArgumentError)
    expect do
      Syrus::Plugin::FamilyDeclaration.build(family: :ecosystem, provider: "Kotlin::Ecosystem", implements: %i[detect_prepare detect_prepare])
    end.to raise_error(ArgumentError)
  end

  it "rejects a claimed legacy point without a complete mapping" do
    expect do
      described_class.define(:incomplete_fixture) do
        shape :facet
        absorbs :prepare_detector
        capability :detect_prepare, composition: :collect, absent: [], tier: :stable, context: String
      end
    end.to raise_error(ArgumentError)
  end

  it "records and validates the capability that indicates language support" do
    family = described_class.define(:language) do
      shape :facet
      indicates_language_support capability: :detect_prepare
      capability :detect_prepare, composition: :collect, absent: [], tier: :stable,
        context: Syrus::Plugin::Context::RepoContext
    end

    expect(family).to be_indicates_language_support
    expect(family.language_support_capability).to eq(:detect_prepare)

    expect do
      described_class.define(:invalid_language) do
        shape :facet
        indicates_language_support capability: :missing
        capability :detect_prepare, composition: :collect, absent: [], tier: :stable,
          context: Syrus::Plugin::Context::RepoContext
      end
    end.to raise_error(ArgumentError)

    expect do
      described_class.define(:invalid_language_context) do
        shape :facet
        indicates_language_support capability: :detect_prepare
        capability :detect_prepare, composition: :collect, absent: [], tier: :stable, context: String
      end
    end.to raise_error(ArgumentError)
  end

  it "requires manifest keys for keyed capabilities" do
    described_class.define(:resolver) do
      shape :facet
      capability :resolve, composition: :keyed, absent: "raises", tier: :stable, context: Object
    end

    expect do
      Syrus::Plugin::FamilyDeclaration.build(family: :resolver, provider: "Resolver", implements: %i[resolve])
    end.to raise_error(ArgumentError)
    expect(
      Syrus::Plugin::FamilyDeclaration.build(family: :resolver, provider: "Resolver", key: :ruby, implements: %i[resolve]).key
    ).to eq(:ruby)
  end
end
