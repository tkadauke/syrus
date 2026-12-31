require "rails_helper"

RSpec.describe Coworkers::ReviewContextContributor do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:job) { Factories.job_with_run(user:, owner_user: user, repository:) }
  let_it_be(:run) { job.runs.first }
  let(:context) { double("review context", id: 19, manifest: { "protected_prompt" => { "sha256" => "abc" } }) }
  let(:persisted) { double("persisted context", id: 19, updated_at: Time.zone.parse("2026-11-07 12:00:00"), persisted_commit_sha: nil) }
  let(:coworker) do
    double(
      "reviewer",
      prepare_review_context!: context,
      review_context_prompt: "restricted exact text",
      finalize_review_memory!: persisted
    )
  end

  before do
    allow(ReviewerTargets).to receive(:resolve).and_return(record: coworker)
  end

  it "adapts protected context without exposing the coworker record to core" do
    expect(described_class.prepare(target: { type: "coworker", reference: "7" }, run:, evidence: nil, criteria: []))
      .to eq(owner: "coworkers", type: "review_context", version: 1,
        manifest: context.manifest, restricted_text: "restricted exact text", persistence_token: "19")
  end

  it "binds its contributed tools to the coworker-review workflow capability" do
    expect(described_class.tool_capability(type: "coworker", reference: "7")).to eq(:submit_coworker_review)
  end

  it "contributes authorized operator links for an archived historical reviewer" do
    persisted_coworker = Coworkers::Coworker.create!(
      owner_user: user, name: "Maya", handle: "maya-links", state: "archived",
      workspace_repo: repository.remote_url
    )

    expect(described_class.operator_links(
      target: { type: "coworker", reference: persisted_coworker.id.to_s }, run:, user:
    )).to eq(
      "journal" => "/api/v1/app/coworkers/#{persisted_coworker.id}/review_journal/#{run.id}",
      "restricted_context" => "/api/v1/app/coworkers/#{persisted_coworker.id}/review_contexts/#{run.id}"
    )
  end

  it "returns an opaque idempotent persistence receipt" do
    expect(described_class.persist(
      target: { type: "coworker", reference: "7" }, run:, context: {}, verdict: "approved",
      update: { key_learning: "Keep the boundary narrow." }
    )).to include(owner: "coworkers", type: "review_memory", key: "19", persisted_at: "2026-11-07T12:00:00Z")
  end

  it "rejects a post-verdict update without a key learning" do
    expect {
      described_class.persist(target: { type: "coworker", reference: "7" }, run:, context: {}, verdict: "approved", update: {})
    }.to raise_error(KeyError) { |error| expect(error.key).to eq("key_learning") }
  end
end
