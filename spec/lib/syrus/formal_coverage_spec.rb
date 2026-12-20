require "rails_helper"
require Rails.root.join("lib/syrus/formal_coverage")

RSpec.describe Syrus::FormalCoverage do
  it "combines a plugin's legacy coverage file with independently stored items" do
    Dir.mktmpdir do |directory|
      formal = Pathname.new(directory)
      formal.join("coverage.json").write(JSON.generate(
        "areas" => [ { "id" => "example" } ],
        "items" => [ { "id" => "legacy" } ],
        "needs_you" => []
      ))
      formal.join("coverage/items").mkpath
      formal.join("coverage/items/independent.json").write(JSON.generate("id" => "independent"))

      coverage = described_class.load(formal.join("coverage.json"))

      expect(coverage.fetch("items").map { |item| item.fetch("id") }).to eq(%w[legacy independent])
    end
  end
end
