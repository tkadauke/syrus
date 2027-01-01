require "rails_helper"

RSpec.describe "workflow outcome overrides", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:job) { Factories.job(user:, repository:) }
  let(:workflow) { job.workflows.last }
  let!(:grader) do
    Step.create!(workflow:, kind: "grader", position: 10, state: "failed", details: {
      "name" => "lint", "required" => true, "technically_overridable" => true,
      "command" => "bin/lint", "exit_code" => 1, "output" => "false positive"
    })
  end

  before do
    sign_in_as(user)
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "a" * 40)
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "plan-v1")
  end

  it "lists exact evidence and records a reasoned UI confirmation for a non-admin operator" do
    get "/api/v1/app/jobs/#{job.id}/workflow_outcome_overrides"
    expect(response).to have_http_status(:ok)
    candidate = JSON.parse(response.body).fetch("candidates").sole
    expect(candidate).to include("policy" => "ask", "gate_kind" => "implementation_grader")

    post "/api/v1/app/jobs/#{job.id}/workflow_outcome_overrides", params: {
      fingerprint_digest: candidate.fetch("fingerprint_digest"), reason: "Known false-positive check"
    }

    expect(response).to have_http_status(:created)
    expect(WorkflowOutcomeOverride.last).to have_attributes(actor: user, channel: "ui", reason: "Known false-positive check")
    expect(WorkflowOutcomeOverride.last.permission_decision).to include("confirmation" => "explicit_ui_confirmation")
  end

  it "refuses an override from a read-only repository collaborator" do
    reader = Factories.user
    repository.repository_memberships.create!(user: reader, role: "read")
    get "/api/v1/app/jobs/#{job.id}/workflow_outcome_overrides"
    digest = JSON.parse(response.body).fetch("candidates").sole.fetch("fingerprint_digest")
    sign_in_as(reader)

    get "/api/v1/app/jobs/#{job.id}/workflow_outcome_overrides"
    expect(JSON.parse(response.body).fetch("candidates").sole).to include("policy" => "deny")

    expect {
      post "/api/v1/app/jobs/#{job.id}/workflow_outcome_overrides", params: {
        fingerprint_digest: digest, reason: "Read-only member"
      }
    }.not_to change(WorkflowOutcomeOverride, :count)

    expect(response).to have_http_status(:forbidden)
  end

  it "accepts the Job display reference the route allows" do
    get "/api/v1/app/jobs/JOB-#{job.id}/workflow_outcome_overrides"

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body).fetch("candidates")).to contain_exactly(include("gate_kind" => "implementation_grader"))
  end

  it "explains a changed commit and offers the required review only for matching evidence" do
    failed = Factories.job_record(user:, repository:, state: "failed")
    attempt = Workflow.create!(job: failed, trigger_kind: "initial", state: "failed", started_at: 1.minute.ago)
    implementation = attempt.steps.create!(kind: "implement", position: 1, state: "succeeded")
      .runs.create!(job: failed, trigger_kind: "initial", state: "succeeded", head_sha: "a" * 40)
    review = attempt.steps.create!(kind: "security_review", position: 2, state: "failed",
      details: { "reviewed_head_sha" => "b" * 40, "required" => true, "failure_code" => "review_evidence_capture_failed" })
    review.runs.create!(job: failed, trigger_kind: "initial", state: "failed")
    path = "/api/v1/app/jobs/#{failed.id}/workflow_outcome_overrides"

    get path
    expect(response.parsed_body.fetch("candidates")).to be_empty
    expect(response.parsed_body.fetch("denied_reviews").sole).to include(
      "step_id" => review.id, "reason_code" => "revision", "message" => I18n.t("repairs.review_denials.revision")
    )

    implementation.update!(head_sha: "b" * 40)
    get path
    expect(response.parsed_body.fetch("denied_reviews")).to be_empty
    candidate = response.parsed_body.fetch("candidates").sole
    expect(candidate).to include("gate_kind" => "required_review", "policy" => "ask")
    post path, params: { fingerprint_digest: candidate.fetch("fingerprint_digest"), reason: "Verified outage" }
    expect(response).to have_http_status(:created)
    expect(WorkflowOutcomeOverride.find(response.parsed_body.dig("override", "id"))).to have_attributes(
      actor: user, reason: "Verified outage", step: review, consumed_at: be_present
    )
  end

  it "refuses stale evidence" do
    post "/api/v1/app/jobs/#{job.id}/workflow_outcome_overrides", params: {
      fingerprint_digest: "stale", reason: "No longer exact"
    }
    expect(response).to have_http_status(:conflict)
  end
end
