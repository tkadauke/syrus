require "rails_helper"

RSpec.describe Monitors::SharedModule do
  def create_module(name = "helpers") = Monitors::SharedModule.create!(name: name)

  it "needs a unique lowercase name" do
    create_module

    expect(described_class.new(name: "helpers")).not_to be_valid
    expect(described_class.new(name: "Not Valid")).not_to be_valid
    expect(described_class.new(name: "")).not_to be_valid
    expect(described_class.new(name: "other_helpers", description: "x" * 501)).not_to be_valid
    expect(described_class.new(name: "other_helpers", description: "Shared helpers")).to be_valid
  end

  it "reads its source from the current version" do
    shared_module = create_module
    expect(shared_module.source).to be_nil

    version = shared_module.versions.create!(number: 1, source: "export const a = 1")
    shared_module.update!(current_version: version)

    expect(shared_module.source).to eq("export const a = 1")
  end

  it "cannot point at another module's version" do
    version = create_module("first").versions.create!(number: 1, source: "x")
    other = create_module("second")
    other.current_version = version

    expect(other).not_to be_valid
    expect(other.errors.of_kind?(:current_version, :other_module)).to be(true)
  end

  describe Monitors::SharedModuleVersion do
    let(:shared_module) { create_module }

    it "needs a source and a unique positive number" do
      shared_module.versions.create!(number: 1, source: "a")

      expect(shared_module.versions.build(number: 1, source: "b")).not_to be_valid
      expect(shared_module.versions.build(number: 2, source: "")).not_to be_valid
      expect(shared_module.versions.build(number: 0, source: "b")).not_to be_valid
      expect(shared_module.versions.build(number: 2, source: "x" * (Monitors::SharedModuleVersion::SOURCE_MAX_BYTES + 1))).not_to be_valid
    end

    it "is immutable and cannot be destroyed" do
      version = shared_module.versions.create!(number: 1, source: "a")
      version.source = "changed"

      expect(version).not_to be_valid
      expect(version.errors.of_kind?(:base, :immutable)).to be(true)
      expect(version.reload.destroy).to be(false)
    end
  end
end
