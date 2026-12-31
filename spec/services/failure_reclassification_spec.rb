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

  it "continues the ladder scope of the previous code, so the reclassified failure does not restart the ladder" do
    provider = run.agent_provider.presence || job.agent_provider
    RepairLadderCursor.lock_for(job: job, agent_provider: provider, problem_code: "provider_usage_limit").advance!

    reclassify

    cursor = RepairLadderCursor.lock_for(job: job, agent_provider: provider, problem_code: "provider_transient")
    expect(cursor.rung_index).to eq(1)
    expect(cursor.problem_code).to eq("provider_usage_limit")
  end

  it "rolls the verdict back when the scope cannot be continued, so a retry still sees the previous code" do
    allow(RepairLadderCursor).to receive(:alias_scope!).and_raise(ActiveRecord::StatementInvalid, "boom")

    expect {
      expect { reclassify }.to raise_error(ActiveRecord::StatementInvalid)
    }.not_to have_enqueued_job(WorkEngine::ReconcileJob).with(hash_including(source: "reclassify_failure", run_id: run.id))
    expect(classification.reload.classification).to eq("provider_usage_limit")

    allow(RepairLadderCursor).to receive(:alias_scope!).and_call_original
    reclassify
    expect(classification.reload.classification).to eq("provider_transient")
  end

  it "asks the reconciler to re-evaluate the retry" do
    expect { reclassify }.to have_enqueued_job(WorkEngine::ReconcileJob).with(
      hash_including(source: "reclassify_failure", job_id: job.id, workflow_id: run.workflow.id, run_id: run.id)
    )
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

  it "fails a deferred landing back to implemented when the new verdict is not retryable" do
    defer_with(LandingFailureCode::TRANSIENT_BLOCKER)
    expect(job.reload).to be_approved

    reclassify("branch_diverged")

    job.reload
    expect(job).to be_implemented
    expect(job.approved_at).to be_nil
    expect(job).not_to be_eligible_for_landing_dispatch
  end

  it "keeps the approval of a deferred landing when the new verdict still defers" do
    defer_with(LandingFailureCode::INFRASTRUCTURE_BLOCKER)

    reclassify("provider_transient")

    job.reload
    expect(job).to be_approved
    expect(job.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
  end

  it "leaves a Job still landing alone" do
    job.update!(landing_failure_code: LandingFailureCode::TRANSIENT_BLOCKER, landing_failure_reason: "landing blocked")

    reclassify

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
  end

  it "does not release the landing pause when the new code still pauses landing" do
    job.user.update!(landing_paused: true)
    defer_with(LandingFailureCode::INFRASTRUCTURE_BLOCKER)

    reclassify("disk_full")

    expect(job.user.reload).to be_landing_paused
  end

  it "keeps a landing pause another Job of the owner still holds" do
    job.user.update!(landing_paused: true)
    defer_with(LandingFailureCode::INFRASTRUCTURE_BLOCKER)
    other = Factories.job_record(user: user, repository: repository, issue_number: 43, pr_number: 8, state: "implemented")
    other.update_columns(landing_failure_code: LandingFailureCode::INFRASTRUCTURE_BLOCKER, landing_failure_reason: "landing blocked")

    reclassify("provider_transient")

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
    expect(job.user.reload).to be_landing_paused
  end

  it "re-reads the landing guards under the Job lock, so a landing started meanwhile is untouched" do
    defer_with(LandingFailureCode::TRANSIENT_BLOCKER)
    stale = Job.find(job.id)
    allow(run).to receive(:job).and_return(stale)
    # Another writer restarts landing after this repair loaded the Job.
    Job.find(job.id).tap { |fresh| fresh.start_landing!; fresh.save! }

    described_class.call(classification: classification, code: "branch_diverged", reason: "wrong", user: user)

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
  end

  it "refuses an unknown code" do
    expect { reclassify("not_a_code") }.to raise_error(described_class::Invalid)
    expect(classification.reload.classification).to eq("provider_usage_limit")
  end

  it "requires a reason" do
    expect { described_class.call(classification: classification, code: "provider_transient", reason: " ", user: user) }
      .to raise_error(described_class::Invalid)
    expect(classification.reload.classification).to eq("provider_usage_limit")
  end
end
