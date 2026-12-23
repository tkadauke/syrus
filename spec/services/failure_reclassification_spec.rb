require "rails_helper"

RSpec.describe FailureReclassification do
  let(:user) { Factories.user(github_token: "ghp_test", admin: true) }
  let(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }
  let(:job) do
    Factories.job_record(user: user, repository: repository, issue_number: 42, pr_number: 7, state: "implemented").tap do |record|
      record.approve!(via: "github_review")
      record.start_landing!
      record.save!
    end
  end
  let(:workflow) { Workflows::AutoMerge.instantiate(job: job) }
  let(:run) do
    workflow.steps.last.runs.create!(job: job, trigger_kind: "auto_merge", agent_provider: workflow.agent_provider, state: "failed", finished_at: Time.current)
  end
  let!(:classification) do
    run.create_run_failure_classification!(
      classification: "provider_usage_limit", confidence: 0.95, retryable: false,
      reason: "usage limit", classified_at: Time.current, provenance: "inferred"
    )
  end

  before { allow(WorkEngine::Reconciler).to receive(:request) }

  def reclassify(code = "provider_transient")
    described_class.call(classification: classification, code: code, reason: "false usage limit", user: user)
  end

  it "writes a typed, repair-owned verdict the classifier never re-derives" do
    reclassify

    expect(classification.reload).to have_attributes(classification: "provider_transient", retryable: true, provenance: "structured")
    expect(classification).to be_written_by_repair
    run.create_run_diagnostic!(error_class: "RuntimeError", error_message: "usage limit reached")

    expect(RunFailureClassifier.persist!(run.reload).classification).to eq("provider_transient")
  end

  it "asks the reconciler to re-evaluate the retry" do
    reclassify

    expect(WorkEngine::Reconciler).to have_received(:request).with(source: "reclassify_failure", job: job, workflow: run.workflow, run: run)
  end

  def defer_with(code)
    job.update!(landing_failure_code: code, landing_failure_reason: "landing blocked")
    job.defer_landing!
    job.save!
  end

  it "re-drives the landing code and releases the landing pause the old verdict caused" do
    job.user.update!(landing_paused: true)
    defer_with(LandingFailureCode::INFRASTRUCTURE_BLOCKER)

    reclassify

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
    expect(job.user.reload).not_to be_landing_paused
  end

  it "re-drives a non-retryable reclassification to an attributable landing failure" do
    defer_with(LandingFailureCode::TRANSIENT_BLOCKER)

    reclassify("branch_diverged")

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::ATTRIBUTABLE_FAILURE)
  end

  it "leaves a Job still landing alone" do
    job.update!(landing_failure_code: LandingFailureCode::TRANSIENT_BLOCKER, landing_failure_reason: "landing blocked")

    reclassify

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
  end

  it "refuses an unknown code" do
    expect { reclassify("not_a_code") }.to raise_error(described_class::Invalid, /not a known failure code/)
    expect(classification.reload.classification).to eq("provider_usage_limit")
  end

  it "requires a reason" do
    expect { described_class.call(classification: classification, code: "provider_transient", reason: " ", user: user) }
      .to raise_error(described_class::Invalid, /reason is required/)
  end
end
