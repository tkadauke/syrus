require "rails_helper"

RSpec.describe Achievements::Registry do
  def definition(**overrides)
    Achievements::Definition.build(**{
      key: "t.one", scope: :user, trigger: "job.landed", evaluator: "T::Eval",
      subject_kinds: %i[job], category: :work, rarity: :bronze
    }.merge(overrides))
  end

  def expect_invalid(*defs)
    registry = described_class.new(defs)
    expect(registry.problems).to include(a_string_including(defs.first.key)), "Expected diagnostics for #{defs.inspect}"
    expect { registry.validate! }.to raise_error(described_class::InvalidRegistry)
  end

  it "ships a valid example catalog" do
    expect(described_class.default.problems).to eq([])
    expect(described_class.default.validate!).to be_a(described_class)
    expect(described_class.default.for_scope(:instance)).not_to be_empty
    expect(described_class.default.for_scope(:user)).not_to be_empty
  end

  it "fetches by key and raises for unknown keys" do
    registry = described_class.new([ definition ])
    expect(registry.fetch("t.one").version).to eq(1)
    expect { registry.fetch("nope") }.to raise_error(KeyError)
  end

  it "reports duplicate keys" do
    expect_invalid(definition, definition)
  end

  it "rejects invalid scope/subject combinations" do
    expect_invalid(definition(scope: :instance, subject_kinds: %i[user]))
    expect_invalid(definition(scope: :user, subject_kinds: %i[installation]))
  end

  it "rejects unknown scopes, categories, rarities, visibilities, and subject kinds" do
    { scope: :team, category: :x, rarity: :y, visibility: :z, subject_kinds: %i[bogus] }.each do |field, value|
      expect_invalid(definition(**{ field => value }))
    end
  end

  it "rejects empty subject kinds, bad keys, versions and identities" do
    { key: "Bad Key", version: 0, trigger: "bad trigger", subject_kinds: [] }.each do |field, value|
      expect_invalid(definition(**{ field => value }))
    end
  end

  it "rejects incompatible presentation metadata" do
    expect(described_class.new([ definition(presentation: { inscription_key: "achievements:t.one.inscription" }) ])).to be_valid
    expect_invalid(definition(visibility: :hidden, presentation: { teaser_key: "x" }))
    expect_invalid(definition(presentation: { bogus: "x" }))
    expect_invalid(definition(presentation: { title_key: "a" * 201 }))
  end

  it "raises InvalidRegistry from validate! with the problem list" do
    expect { described_class.new([ definition, definition ]).validate! }
      .to raise_error(described_class::InvalidRegistry) { |error| expect(error.problems).to be_present }
  end
end
