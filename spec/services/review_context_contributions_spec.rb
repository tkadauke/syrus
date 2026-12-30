require "rails_helper"

RSpec.describe ReviewContextContributions do
  let(:provider) do
    Class.new do
      include Syrus::Plugin::ReviewContextContributor
      def self.target_type = "synthetic"
      def self.prepare(target:, **) = { owner: "synthetic", type: "review_context", version: 1,
        manifest: { files: [ "safe.md" ] }, restricted_text: "secret context", persistence_token: target.fetch("reference") }
      def self.persist(target:, **) = { owner: "synthetic", type: "journal", key: target.fetch("reference"), version: 1, persisted_at: Time.current.iso8601 }
    end
  end

  before do
    allow(Syrus::Plugin::ReviewContributions).to receive(:contributions).and_call_original
    allow(Syrus::Plugin::ReviewContributions).to receive(:contributions).with(:review_context_contributors).and_return([ provider ])
  end

  it "separates the safe manifest from restricted exact text and returns an opaque receipt" do
    context = described_class.prepare(target: { type: "synthetic", reference: "7" }, run: nil, evidence: nil, criteria: [])
    expect(context).to include("manifest" => { "files" => [ "safe.md" ] }, "restricted_text" => "secret context")
    expect(context).to be_frozen
    expect(described_class.persist(target: { type: "synthetic", reference: "7" }, run: nil, context:, verdict: "approved", update: {}))
      .to include("owner" => "synthetic", "key" => "7", "version" => 1)
  end

  it "fails closed when a disabled or unhealthy provider is withheld" do
    allow(Syrus::Plugin::ReviewContributions).to receive(:contributions).with(:review_context_contributors).and_return([])
    expect { described_class.prepare(target: { type: "synthetic" }, run: nil, evidence: nil, criteria: []) }
      .to raise_error(described_class::Unavailable)
  end

  it "rejects oversized restricted prompt text" do
    limit = "x" * described_class::MAX_RESTRICTED_TEXT_BYTES
    context = { owner: "synthetic", type: "review_context", version: 1, manifest: {} }
    allow(provider).to receive(:prepare).and_return(context.merge(restricted_text: limit), context.merge(restricted_text: limit + "x"))
    prepare = -> { described_class.prepare(target: { type: "synthetic" }, run: nil, evidence: nil, criteria: []) }

    expect(prepare.call.fetch("restricted_text")).to eq(limit)
    expect { prepare.call }.to raise_error(ArgumentError)
  end
end
