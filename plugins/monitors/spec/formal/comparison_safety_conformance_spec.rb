require "rails_helper"
require "open3"

RSpec.describe "Comparison safety model conformance", :monitors do
  before { skip "node is not available" unless system("node --version", out: File::NULL, err: File::NULL) }

  VALUES = {
    "null" => nil, "zero" => 0, "one" => 1, "x" => "x", "xy" => "xy",
    "empty_array" => [], "x_array" => [ "x" ],
    "empty_object" => {}, "x_object" => { "x" => 1 }, "zero_one" => [ 0, 1 ]
  }.freeze

  cases = FormalConformance.cases("comparison_safety")

  it "covers every comparison pair over missing, null, numbers, strings, arrays and objects" do
    pairs = cases.map do |item|
      [ item.values_at("old_operator", "old_expected"), item.values_at("new_operator", "new_expected") ]
    end
    comparisons = pairs.flatten(1).uniq
    expect(comparisons).not_to be_empty
    expect(pairs).to match_array(comparisons.product(comparisons))
    # The runner observes missing and every sample except the range operand.
    observations = [ "missing" ] + (VALUES.keys - [ "zero_one" ])
    cases.each do |item|
      expect(item.values_at("old_accepts", "new_accepts").map(&:size)).to all(eq(observations.size))
    end
  end

  it "matches the real Ruby classifier and real JavaScript runner" do
    output, error, status = Open3.capture3(
      "node", File.expand_path("fixtures/comparison_safety_cases.mjs", __dir__),
      stdin_data: JSON.generate(cases)
    )
    raise "comparison runner failed: #{error}" unless status.success?

    runner_results = JSON.parse(output)
    cases.each_with_index do |item, index|
      old_comparison = Monitors::Comparison.build(item.fetch("old_operator"), VALUES.fetch(item.fetch("old_expected")))
      new_comparison = Monitors::Comparison.build(item.fetch("new_operator"), VALUES.fetch(item.fetch("new_expected")))

      expect(Monitors::Comparison.relaxed?(old_comparison, new_comparison)).to eq(item.fetch("relaxed"))
      expect(runner_results.fetch(index)).to eq(
        "old_accepts" => item.fetch("old_accepts"), "new_accepts" => item.fetch("new_accepts")
      )
      item.fetch("new_accepts").zip(item.fetch("old_accepts")).each do |new_accepts, old_accepts|
        expect(old_accepts).to be(true) if !item.fetch("relaxed") && new_accepts
      end
    end
  end
end
