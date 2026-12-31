require "rails_helper"

RSpec.describe RuntimeImages::Verifications::CandidateVerifier do
  it "returns the configured check from the shared suite result" do
    expected = RuntimeImages::Verifications::Result.pass(evidence_references: [ { "kind" => "smoke" } ])
    image = RuntimeImage.new(id: 1)
    context = { build_request_id: 123 }
    probe = lambda do |image:, build_request_id:|
      { "smoke_test" => expected } if image.id == 1 && build_request_id == context.fetch(:build_request_id)
    end
    suite = RuntimeImages::Verifications::CandidateSuite.new(probe)

    result = described_class.new(suite, "smoke_test").call(image: image, context: context, ignored: true)

    expect(result).to equal(expected)
  end

  it "fails when the suite omits the configured check" do
    suite = RuntimeImages::Verifications::CandidateSuite.new(->(**) { {} })
    verifier = described_class.new(suite, "smoke_test")

    expect { verifier.call(image: RuntimeImage.new, context: {}) }.to raise_error(KeyError)
  end
end
