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
    comparison_count = Math.sqrt(cases.size).to_i
    expect(comparison_count * comparison_count).to eq(cases.size)
    expect(cases.first.fetch("old_accepts").size).to eq(10)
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
