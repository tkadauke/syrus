require "rails_helper"

RSpec.describe Coworkers::AutonomyInbox do
  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-autonomy-inbox", workspace_repo: repository.remote_url)
  end

  it "lists the last day's autonomous actions with evidence, guardrails, and a digest" do
    job = Factories.job_record(user: owner, repository:, state: "approved", filed_by_coworker_id: coworker.id)
    Permissions::CoworkerAudit.record!("coworker_job_autonomy_action", owner:, coworker:,
      repository_id: repository.id, job_id: job.id, permission_rule_id: 42, autonomous_action: "approve_job",
      evidence: { implementation_head: "abc123" }, guardrail_outcomes: { required_reviews: { passed: true } })

    payload = described_class.new(coworker:, user: owner).call

    expect(payload[:digest]).to eq("approve_job" => 1)
    expect(payload[:actions].first).to include(
      action: "approve_job", rule_id: 42, evidence: { "implementation_head" => "abc123" },
      guardrail_outcomes: { "required_reviews" => { "passed" => true } }, hold_available: true
    )
    expect(payload[:actions].first.fetch(:job)).to include(slug: job.slug, held: false)
  end

  it "keeps older inbox actions out of the daily digest" do
    travel_to(2.days.ago) do
      Permissions::CoworkerAudit.record!("coworker_job_autonomy_action", owner:, coworker:, autonomous_action: "retry_job")
    end

    payload = described_class.new(coworker:, user: owner).call
    expect(payload[:actions].size).to eq(1)
    expect(payload[:digest]).to be_empty
  end
end
