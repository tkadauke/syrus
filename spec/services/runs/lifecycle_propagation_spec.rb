require "rails_helper"

RSpec.describe Runs::LifecyclePropagation, :ci_only do
  it "captures the provider credential generation when a run starts" do
    user = Factories.user(codex_auth_mode: "api_key", codex_api_key: "sk-test")
    job = Factories.job_with_run(user: user, repository: Factories.repository(user: user), agent_provider: "codex")
    run = job.initial_run
    account = user.default_provider_account("codex")
    run.update!(agent_provider: "codex", provider_account: account)

    run.start!

    expect(run.provider_credential_generation).to eq(account.credential_generation)
  end

  describe ".in_place_retry_classification?" do
    let_it_be(:job) { Factories.job_with_run }
    let(:run) { job.initial_run }
    let(:step) { run.step }

    it "uses the recovery declaration for a retryable failure" do
      step.update!(details: step.details.to_h.merge("failure_code" => "timeout"))
      classification = AutoRetryFailureClassifier::Result.new(
        classification: "timeout", retryable: true, reason: "timed out"
      )

      expect(described_class.in_place_retry_classification?(classification, step:, run:)).to be(true)
    end

    it "does not retry in place when the classifier says the failure is not retryable" do
      step.update!(details: step.details.to_h.merge("failure_code" => "timeout"))
      classification = AutoRetryFailureClassifier::Result.new(
        classification: "timeout", retryable: false, reason: "not retryable"
      )

      expect(described_class.in_place_retry_classification?(classification, step:, run:)).to be(false)
    end

    it "retries a grade-loop iteration in place when its declaration is automatic" do
      step.update!(kind: "grader", details: step.details.to_h.merge("failure_code" => "worker_died"))
      classification = AutoRetryFailureClassifier::Result.new(
        classification: "worker_died", retryable: true, reason: "worker disappeared"
      )

      expect(described_class.in_place_retry_classification?(classification, step:, run:)).to be(true)
    end

    # Rerunning the collect in place only re-reads the same failed graders, so
    # each attempt failed again at once and spent the retry budget. Failing
    # instead lets the failed-step retry run the graders themselves.
    it "never retries in place a collect that failed only on grader infrastructure" do
      step.update!(kind: "grader_collect", details: step.details.to_h.merge(
        "failure_code" => "timeout", Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true
      ))
      classification = AutoRetryFailureClassifier::Result.new(
        classification: "timeout", retryable: true, reason: "required graders failed due to infrastructure"
      )

      expect(described_class.in_place_retry_classification?(classification, step:, run:)).to be(false)
    end

    it "still retries in place a collect whose own Run hit infrastructure" do
      step.update!(kind: "grader_collect", details: step.details.to_h.merge("failure_code" => "worker_died"))
      classification = AutoRetryFailureClassifier::Result.new(
        classification: "worker_died", retryable: true, reason: "worker disappeared"
      )

      expect(described_class.in_place_retry_classification?(classification, step:, run:)).to be(true)
    end

    it "leaves iteration recovery to an active retry-until loop" do
      step.update!(kind: "grader", loop_id: "grade-loop", iteration: 1,
        details: step.details.to_h.merge("failure_code" => "timeout"))
      classification = AutoRetryFailureClassifier::Result.new(
        classification: "timeout", retryable: true, reason: "timed out"
      )

      expect(described_class.in_place_retry_classification?(classification, step:, run:)).to be(false)
    end
  end

  it "clears stale failure evidence when a run is later reconciled to succeeded" do
    job = Factories.job_with_run
    run = job.initial_run
    run.update!(state: "succeeded", finished_at: Time.current)
    run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: "grader failed")
    run.create_run_failure_classification!(
      classification: "worker_died_under_resource_pressure",
      confidence: 0.95,
      retryable: true,
      reason: "stale",
      classified_at: Time.current
    )

    described_class.succeeded!(run.reload)

    expect(run.reload.run_diagnostic).to be_nil
    expect(run.run_failure_classification).to be_nil
  end

  it "records Codex success against the run's provider account" do
    user = Factories.user(codex_auth_mode: "api_key", codex_api_key: "sk-test")
    job = Factories.job_with_run(user: user, repository: Factories.repository(user: user), agent_provider: "codex")
    run = job.initial_run
    account = user.default_provider_account("codex")
    run.update!(state: "succeeded", step: nil, agent_provider: "codex", provider_account: account, finished_at: Time.current)

    described_class.succeeded!(run.reload)

    expect(ProviderAvailabilityEvidence.find_by!(run: run, status: "available").account_id).to eq(account.public_id)
  end

  it "records usage evidence from structured outcome and run model, not diagnostic prose extraction" do
    job = Factories.job_with_run(agent_provider: "codex")
    run = job.initial_run
    run.update!(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: ProviderUsageLimit::OUTCOME,
      model: "gpt-5.5",
      step: nil,
      finished_at: Time.current
    )
    run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: "provider usage limit exhausted for model for")

    described_class.failed!(run.reload)

    evidence = ProviderAvailabilityEvidence.find_by!(run: run, status: "exhausted")
    expect(evidence.model).to eq("gpt-5.5")
  end

  # Without this evidence the fault is invisible to availability, so nothing
  # marks the provider unusable and routing keeps sending work into a refusal
  # it cannot recover from. The evidence row is the whole failover trigger.
  it "records refused-model evidence so availability can fail the provider over" do
    job = Factories.job_with_run(agent_provider: "codex")
    run = job.initial_run
    run.update!(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: ProviderModelUnsupported::OUTCOME,
      model: "gpt-5.5",
      step: nil,
      finished_at: Time.current
    )
    run.create_run_diagnostic!(
      error_class: "Steps::Base::StepFailed",
      error_message: "The 'gpt-5.5' model is not supported when using Codex with a ChatGPT account."
    )

    described_class.failed!(run.reload)

    evidence = ProviderAvailabilityEvidence.find_by!(run: run, status: "model_unsupported")
    expect(evidence.model).to eq("gpt-5.5")
    expect(evidence.source).to eq("codex_invocation_model_unsupported")
  end

  it "records refused-model evidence for the provider default without reading the model from prose" do
    job = Factories.job_with_run(agent_provider: "codex")
    run = job.initial_run
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: ProviderModelUnsupported::OUTCOME, step: nil, finished_at: Time.current)
    record = run.run_failure_classification || run.build_run_failure_classification
    record.update!(
      classification: ProviderModelUnsupported::CLASSIFICATION,
      confidence: 0.95,
      retryable: false,
      reason: "provider refused the requested model",
      classified_at: Time.current
    )
    run.create_run_diagnostic!(
      error_class: "Steps::Base::StepFailed",
      error_message: "The 'gpt-5.2-codex' model is not supported when using Codex with a ChatGPT account."
    )

    described_class.failed!(run.reload)

    expect(ProviderAvailabilityEvidence.find_by!(run: run, status: "model_unsupported").model).to be_blank
  end

  it "does not record refused-model evidence for an ordinary agent failure" do
    job = Factories.job_with_run(agent_provider: "codex")
    run = job.initial_run
    run.update!(state: "failed", agent_provider: "codex", agent_outcome: "turn_failed", step: nil, finished_at: Time.current)
    run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: "the grader failed")

    described_class.failed!(run.reload)

    expect(ProviderAvailabilityEvidence.where(run: run, status: "model_unsupported")).to be_empty
  end

  it "does not record usage evidence from generic billing prose without structured provider outcome" do
    job = Factories.job_with_run(agent_provider: "codex")
    run = job.initial_run
    run.update!(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "turn_failed",
      step: nil,
      finished_at: Time.current
    )
    run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: "PR body mentions billing copy")

    described_class.failed!(run.reload)

    expect(ProviderAvailabilityEvidence.where(run: run, status: "exhausted")).to be_empty
  end

  it "does not turn ordinary agent log billing words into exhausted provider evidence" do
    job = Factories.job_with_run(agent_provider: "codex")
    run = job.initial_run
    run.update!(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "turn_failed",
      step: nil,
      finished_at: Time.current
    )
    JobLog.append!(
      run: run,
      chunk: "Feature spec failed: customer quota is exhausted on the billing plan screen.",
      kind: "agent_log"
    )

    described_class.failed!(run.reload)

    expect(run.reload.run_failure_classification.classification).not_to eq("provider_usage_limit")
    expect(ProviderAvailabilityEvidence.where(run: run, status: "exhausted")).to be_empty
  end

  it "records rate-limit evidence from explicit provider rate-limit outcomes" do
    job = Factories.job_with_run(agent_provider: "codex")
    run = job.initial_run
    run.update!(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "rate_limited",
      step: nil,
      finished_at: Time.current
    )
    run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: "provider request delayed")

    described_class.failed!(run.reload)

    evidence = ProviderAvailabilityEvidence.find_by!(run: run, status: "rate_limited")
    expect(evidence.source).to eq("codex_invocation_rate_limit")
  end

  it "does not record rate-limit evidence from diagnostic 429 prose without explicit provider outcome" do
    job = Factories.job_with_run(agent_provider: "codex")
    run = job.initial_run
    run.update!(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "turn_failed",
      step: nil,
      finished_at: Time.current
    )
    run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: "HTTP 429 too many requests")

    described_class.failed!(run.reload)

    expect(ProviderAvailabilityEvidence.where(run: run, status: "rate_limited")).to be_empty
  end
end
