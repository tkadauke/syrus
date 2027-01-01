require "rails_helper"

RSpec.describe "Operator repair decisions" do
  let_it_be(:user) { Factories.user }
  let_it_be(:job) { Factories.job_record(user:, repository: Factories.repository(user:), state: "failed") }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "initial", state: "failed", started_at: 1.minute.ago) }
  let(:step) { workflow.steps.create!(kind: "implement", state: "failed", position: 1) }
  let(:run) { step.runs.create!(job:, trigger_kind: "initial", agent_provider: "claude", state: "failed") }

  it "matches the budget and alternate route decisions with a healthy source" do
    candidates = %w[claude codex].map do |provider|
      adapter = AgentProviders.for(provider)
      allow(adapter).to receive(:configured_for_user?).and_return(true)
      allow(adapter).to receive(:configured_for_account?).and_return(true)
      ProviderRouting::Resolver::Candidate.new(provider:, model: nil, effort_level: nil)
    end
    resolution = ProviderRouting::Resolver::Resolution.new(
      candidates:, source_scope: "repository", source_id: job.repository_id,
      matched_rule: nil, match_details: {}, fallback: false, reason: "fixture"
    )
    allow(ProviderRouting::Resolver).to receive(:resolve).and_call_original
    allow(ProviderRouting::Resolver).to receive(:resolve).with(hash_including(job:)).and_return(resolution)
    FormalConformance.cases("operator_repairs").uniq { |row| row.values_at("previous", "closed_circuit") }.each do |row|
      allow(App::ProviderAvailability).to receive(:for_user) do |_, provider, **|
        { open: provider == "codex" && !row.fetch("closed_circuit") }
      end
      run.update!(agent_outcome: "error_max_turns", agent_turns: row.fetch("previous"))
      choices = Repairs::Availability.new(job.reload).offered_choices.index_by(&:operation)
      expect(choices["increase_budget"]&.turns).to eq(row["budget"])
      expect(choices.key?("switch_provider")).to eq(row.fetch("alternate"))
    end
  end

  it "matches required and optional review decisions for typed outages and unrelated failures" do
    head = "a" * 40
    workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
      .runs.create!(job:, trigger_kind: "initial", state: "succeeded", head_sha: head)
    review = workflow.steps.create!(kind: "adversarial_review", position: 2, state: "failed")
    review.runs.create!(job:, trigger_kind: "initial", state: "failed")
    FormalConformance.cases("operator_repairs").uniq { |row| row.values_at("optional", "unavailable") }.each do |row|
      code = row.fetch("unavailable") ? "review_evidence_capture_failed" : "review_evidence_mismatch"
      review.update!(details: { "required" => !row.fetch("optional"), "reviewed_head_sha" => head, "failure_code" => code })
      candidates = WorkflowOutcomeOverrides::CandidateResolver.for_job(job.reload)
      gate = row.fetch("optional") ? "optional_review" : "required_review"
      expect(candidates.map { |candidate| candidate.gate_failure[:gate_kind] }).to eq(row.fetch("skip") ? [ gate ] : [])
    end
  end
end
