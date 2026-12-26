require "rails_helper"

RSpec.describe "Deploy secret redaction model conformance" do
  cases = FormalConformance.cases("deploy_secret_redaction")
  streams = {
    "overlapping" => { secrets: [ "abc", "ab", "bc" ], text: "xabcy" },
    "marker_collision" => { secrets: [ "credential" ], text: "xcredentialy" }
  }.freeze

  it "covers every chunking of the overlapping-secret stream" do
    expect(cases.map { |example| example.fetch("cut_mask") }).to eq((0...16).to_a)
  end

  cases.each do |example|
    it "matches the model for cut mask #{example.fetch('cut_mask')}" do
      cut_mask = example.fetch("cut_mask")
      streams.each_value do |stream|
        text = stream.fetch(:text)
        start = 0
        chunks = (0...(text.length - 1)).filter_map do |index|
          next unless cut_mask[index] == 1

          text[start..index].tap { start = index + 1 }
        end + [ text[start..] ]
        redactor = Steps::Deploy::StreamRedactor.new(stream.fetch(:secrets))
        output = chunks.map { |chunk| redactor.feed(chunk) }.join + redactor.finish

        expect(stream.fetch(:secrets).none? { |secret| output.include?(secret) }).to eq(example.fetch("safe"))
      end
    end
  end
end
