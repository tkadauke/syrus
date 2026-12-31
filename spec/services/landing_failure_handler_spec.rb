require "rails_helper"

RSpec.describe LandingFailureHandler do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }

  def landing_job
    Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 42,
      pr_number: 7,
      state: "implemented"
    ).tap do |job|
      job.approve!(via: "github_review")
      job.start_landing!
      job.save!
    end
  end

  def auto_merge_run(job)
    workflow = Workflows::AutoMerge.instantiate(job: job)
    step = workflow.steps.last
    step.runs.create!(job: job, trigger_kind: "auto_merge", agent_provider: workflow.agent_provider)
  end

  def declare(run, code, message: "declared by the step")
    RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: message, problem_code: code)
  end

  # The outcome comes from the declared Problem (or an explicit code), never
  # from the reason text.
  describe "transient failures" do
    %w[github_api_transient git_transport_transient prepare_network_transient worker_died].each do |code|
      it "keeps the approval and defers a declared #{code} problem whatever the reason says" do
        job = landing_job
        approved_at = job.approved_at

        described_class.call(job: job, reason: "something unrelated", problem: Problem[code])

        expect(job.reload).to be_approved
        expect(job.approved_at).to eq(approved_at)
        expect(job.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
        expect(job.user.reload).not_to be_landing_paused
      end
    end

    it "fails instead of deferring once runaway protection is active" do
      job = landing_job
      job.update!(runaway_protection: "too_many_failed_workflows", runaway_protection_at: Time.current)

      described_class.call(job: job, reason: "prepare", problem: Problem[:prepare_network_transient])

      expect(job.reload).to be_implemented
      expect(job.approved_at).to be_nil
      expect(job.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
    end

    it "still holds a runaway-protected Job's landing that found no capable worker" do
      job = landing_job
      job.update!(runaway_protection: "too_many_failed_workflows", runaway_protection_at: Time.current)

      described_class.call(job: job, reason: "waiting", code: LandingFailureCode::NO_CAPABLE_WORKER)

      expect(job.reload).to be_approved
    end
  end

  # Regression: text that used to match a pattern must not change the outcome
  # of a failure whose declared Problem says it is the change's own.
  describe "reason text that looks like an infrastructure failure" do
    [
      "API rate limit exceeded in test output",
      "Octokit::BadGateway: 502 Bad Gateway",
      "prepare command failed (exit 5)",
      "Errno::ENOSPC: No space left on device",
      "no_capable_worker: no live worker",
      "merge_train: missing built base SHA; rebuild required",
      "landing start blocked: something"
    ].each do |reason|
      it "fails landing and clears approval for a declared grader failure mentioning: #{reason.truncate(40)}" do
        job = landing_job
        run = auto_merge_run(job)
        declare(run, "grader_failure")

        described_class.call(job: job, run: run, reason: reason)

        expect(job.reload).to be_implemented
        expect(job.approved_at).to be_nil
        expect(job.landing_failure_code).to eq(LandingFailureCode::ATTRIBUTABLE_FAILURE)
        expect(user.reload).not_to be_landing_paused
      end
    end

    it "does not defer a failure with no declared problem just because the text names an outage" do
      job = landing_job

      described_class.call(job: job, reason: "Octokit::ServiceUnavailable: 503 No server is currently available")

      expect(job.reload).to be_implemented
      expect(job.approved_at).to be_nil
    end
  end

  it "fails ordinary landing failures back to implemented and clears approval" do
    job = landing_job

    described_class.call(job: job, reason: "auto_merge: required grader failed")

    expect(job.reload).to be_implemented
    expect(job.approved_at).to be_nil
    expect(job.landing_failure_reason).to eq("auto_merge: required grader failed")
    expect(user.reload.landing_paused).to eq(false)
  end

  it "pauses landing and preserves approval for a declared disk_full problem" do
    job = landing_job
    run = auto_merge_run(job)
    approved_at = job.approved_at
    declare(run, "disk_full", message: "disk full during push")

    described_class.call(job: job, run: run, reason: "the worker cannot accept more bytes right now")

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::INFRASTRUCTURE_BLOCKER)
    expect(job).to be_approved
    expect(job.approved_at).to eq(approved_at)
    expect(user.reload).to be_landing_paused
    expect(run.job_logs.pluck(:chunk)).to include(include("landing_queue: paused landing"))
  end

  it "uses a persisted run classification for deferral even when the explanation wording changes" do
    job = landing_job
    run = auto_merge_run(job)
    approved_at = job.approved_at
    RunFailureClassification.create!(
      run: run, classification: "mcp_sidecar_failure", retryable: true, confidence: 0.75,
      reason: "The agent sidecar failed or disconnected.", classified_at: Time.current
    )

    described_class.call(job: job, run: run, reason: "landing support process exited before reporting readiness")

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
    expect(job).to be_approved
    expect(job.approved_at).to eq(approved_at)
    expect(user.reload).not_to be_landing_paused
  end

  it "defers a declared rebase cap problem without pausing landing" do
    job = landing_job
    run = auto_merge_run(job)
    approved_at = job.approved_at
    declare(run, "rebase_cap_reached")

    described_class.call(job: job, run: run, reason: "anything")

    expect(job.reload).to be_approved
    expect(job.approved_at).to eq(approved_at)
    expect(job.landing_failure_code).to eq(LandingFailureCode::REBASE_CAP_REACHED)
    expect(user.reload.landing_paused).to eq(false)
    expect(run.job_logs.pluck(:chunk)).to include(include("deferred landing because the rebase cap was reached"))
  end

  it "names the capability hold, not the rebase cap, for an explicit no_capable_worker code" do
    job = landing_job
    run = auto_merge_run(job)

    described_class.call(job: job, run: run, reason: "no live worker", code: LandingFailureCode::NO_CAPABLE_WORKER)

    expect(job.reload).to be_approved
    expect(job.landing_failure_code).to eq(LandingFailureCode::NO_CAPABLE_WORKER)
    chunks = run.job_logs.pluck(:chunk)
    expect(chunks).to include(include("deferred landing because no live worker can run a landing step"))
    expect(chunks).not_to include(include("rebase cap"))
  end

  it "preserves approval for a declared merge_train_rebuild_required problem" do
    job = landing_job
    run = auto_merge_run(job)
    approved_at = job.approved_at
    declare(run, "merge_train_rebuild_required")

    described_class.call(job: job, run: run, reason: "integration branch needs a fresh build")

    expect(job.reload.landing_failure_code).to eq(LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED)
    expect(job).to be_approved
    expect(job.approved_at).to eq(approved_at)
    expect(run.job_logs.pluck(:chunk)).to include(include("merge-train validation is stale or incomplete"))
  end

  it "does not treat rebuild-required wording as a rebuild without the declared problem" do
    job = landing_job

    described_class.call(job: job, reason: "merge_train: members not in :landing (5457, 5467); rebuild required")

    expect(job.reload).to be_implemented
    expect(job.approved_at).to be_nil
  end

  it "lets an explicit code override reason text" do
    job = landing_job

    described_class.call(job: job, reason: "Octokit::BadGateway", code: LandingFailureCode::ATTRIBUTABLE_FAILURE)

    expect(job.reload).to be_implemented
  end

  describe ".stale_merge_train_base?" do
    it "reads the stored code, not text" do
      expect(described_class.stale_merge_train_base?(LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED)).to be(true)
      expect(described_class.stale_merge_train_base?(LandingFailureCode::TRANSIENT_BLOCKER)).to be(false)
      expect(described_class.stale_merge_train_base?(nil)).to be(false)
      expect(described_class.stale_merge_train_base?("merge_train: base moved from a to b; rebuild required")).to be(false)
    end
  end
end
