require "rails_helper"

RSpec.describe AutoRetryFailureClassifier do
  let(:job) { Factories.job }
  let(:workflow) { job.latest_workflow }
  let(:step) { workflow.first_step }
  let(:run) { step.runs.first }

  def persist_auth_expiry!
    classification = run.run_failure_classification || run.build_run_failure_classification
    classification.update!(
      classification: ProviderAuthFailure::CLASSIFICATION,
      retryable: false,
      confidence: 0.95,
      reason: "The provider authentication token expired and needs operator reauthorization.",
      classified_at: Time.current
    )
  end

  def fail_run!(agent_outcome: nil, error_class: nil, error_message: nil)
    run.update!(state: "failed", agent_outcome: agent_outcome, finished_at: Time.current)
    step.update!(state: "failed", finished_at: Time.current)
    workflow.update!(state: "failed", finished_at: Time.current)
    run.create_run_diagnostic!(error_class: error_class, error_message: error_message) if error_class
  end

  it "classifies worker death as retryable" do
    fail_run!(agent_outcome: "worker_died")

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("worker_died")
  end

  it "classifies max-turn failures as non-retryable" do
    fail_run!(agent_outcome: "error_max_turns")

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_retryable
    expect(result.reason).to eq("agent exhausted max turns")
  end

  it "classifies oversized Muse workspace rules as non-retryable" do
    fail_run!(agent_outcome: "muse_rules_context_too_large")

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_retryable
    expect(result.classification).to eq("muse_rules_context_too_large")
  end

  it "does not retry known code/config failures from diagnostics" do
    fail_run!(error_class: "Steps::Base::StepFailed", error_message: "agent produced no changes")

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_retryable
    expect(result.classification).to eq("non_retryable_failure")
  end

  it "uses the persisted retryable run classification before non-retryable message patterns" do
    fail_run!(error_class: "Steps::Base::StepFailed", error_message: "required grader failed after worker died")
    run.run_failure_classification&.destroy!
    run.create_run_failure_classification!(
      classification: "worker_died",
      retryable: true,
      confidence: 0.95,
      reason: "worker process disappeared while the grader was active",
      classified_at: Time.current
    )

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("worker_died")
  end

  it "keeps genuine grader test failures non-retryable through their classification" do
    fail_run!(error_class: "Steps::Base::StepFailed", error_message: "required grader failed")
    run.run_failure_classification&.destroy!
    run.create_run_failure_classification!(
      classification: "grader_failure",
      retryable: false,
      confidence: 0.9,
      reason: "grader command exited non-zero",
      classified_at: Time.current
    )

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_retryable
    expect(result.classification).to eq("grader_failure")
  end

  it "does not retry an exhausted deleted snapshot base ref fallback" do
    fail_run!(
      error_class: "WorkflowSourceSnapshots::BaseRefUnavailableError",
      error_message: "immutable source checkout cannot resolve deleted base ref origin/syrus/deleted-parent"
    )
    run.run_failure_classification&.destroy!
    run.create_run_failure_classification!(
      classification: "source_snapshot_base_ref_unavailable",
      retryable: false,
      confidence: 1.0,
      reason: "Neither the parent merge commit nor default branch resolves.",
      classified_at: Time.current
    )

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_retryable
    expect(result.classification).to eq("source_snapshot_base_ref_unavailable")
  end

  it "retries no-diff runs caused by agent background-wait misconceptions" do
    fail_run!(
      error_class: "Steps::Base::AgentGaveUpWaiting",
      error_message: "agent ended with no repository diff after expecting a background command or ScheduleWakeup to continue this Step Run"
    )

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("Steps::Base::AgentGaveUpWaiting")
  end

  it "recognizes known non-retryable messages without a workflow" do
    expect(described_class.non_retryable_message?("auto_merge: PR is dirty and rebase cap reached")).to be(true)
  end

  it "recognizes branch divergence as non-retryable" do
    expect(described_class.non_retryable_message?("PR branch changed before Syrus could push WF-123")).to be(true)
  end

  it "recognizes missing remote branch workspace setup as non-retryable" do
    expect(described_class.non_retryable_message?("remote branch syrus/direct-156 does not exist; non-retryable workspace setup failure")).to be(true)
  end

  it "recognizes stale merge-train reconciliation heads as non-retryable rebuild failures" do
    message = "merge_train_reconcile: built integration branch syrus/merge-train-epic-1-2 at abc123 is unavailable; rebuild required"

    expect(described_class.non_retryable_message?(message)).to be(true)
  end

  it "recognizes stale merge-train agent rebase checkouts as non-retryable rebuild failures" do
    message = "merge_train_agent_rebase: checkout is on syrus/issue-1, not integration branch syrus/job-bundle-4705; rebuild required"

    expect(described_class.non_retryable_message?(message)).to be(true)
  end

  it "recognizes unresolved merge-train rebase conflicts as non-retryable" do
    expect(described_class.non_retryable_message?("merge_train: rebase for syrus/issue-3 was not completed")).to be(true)
  end

  it "classifies timeout diagnostics as retryable" do
    fail_run!(error_class: "Timeout::Error", error_message: "execution expired")

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("Timeout::Error")
  end

  it "classifies database connection exhaustion diagnostics as retryable" do
    fail_run!(
      error_class: "ActiveRecord::ConnectionNotEstablished",
      error_message: "Mysql2::Error: Too many connections"
    )

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("ActiveRecord::ConnectionNotEstablished")
  end

  it "classifies mcp_sidecar_failed as retryable" do
    fail_run!(agent_outcome: "mcp_sidecar_failed")

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("mcp_sidecar_failed")
    expect(result.reason).to eq("MCP sidecar failed to start or connect")
  end

  it "classifies provider server_error outcomes as retryable" do
    fail_run!(agent_outcome: "server_error")

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("server_error")
    expect(result.reason).to eq("provider reported a server-side transient error")
  end

  it "classifies GitHub bad-gateway diagnostics as retryable" do
    fail_run!(
      error_class: "Octokit::BadGateway",
      error_message: "POST https://api.github.com/repos/tkadauke/syrus/pulls: Server Error"
    )

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("Octokit::BadGateway")
  end

  # Retrying a refused model cannot work, so it must not consume the retry
  # budget. One real incident spent 25 merge-train attempts over 90 minutes
  # on exactly this.
  it "classifies a refused model as non-retryable" do
    fail_run!(agent_outcome: "turn_failed")
    run.update!(agent_provider: "codex")
    record = run.run_failure_classification || run.build_run_failure_classification
    record.update!(
      classification: ProviderModelUnsupported::CLASSIFICATION,
      retryable: false,
      confidence: 0.95,
      reason: "The provider refused the model it was asked for.",
      classified_at: Time.current
    )

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_retryable
    expect(result.classification).to eq("provider_model_unsupported")
  end

  it "classifies the refused-model agent outcome as non-retryable even with no classification row" do
    fail_run!(agent_outcome: ProviderModelUnsupported::OUTCOME)
    run.update!(agent_provider: "codex")
    run.run_failure_classification&.destroy

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_retryable
  end

  it "keeps a declared content refusal retryable when no classification row exists" do
    fail_run!(error_class: "Steps::Base::StepFailed", error_message: "agent reported provider_content_refused")
    run.update!(agent_provider: "codex")
    run.run_diagnostic.update!(problem_code: ProviderContentRefusal::CLASSIFICATION)
    run.run_failure_classification&.destroy!

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq(ProviderContentRefusal::CLASSIFICATION)
  end

  # A token can expire between admission and use -- production saw one go
  # between 09:03 and 09:28 -- so no availability check at admission can
  # prevent it, and the run that discovers it is the one that pays. The
  # provider is the broken part, not the work, so the attempt is worth
  # retrying wherever else it can go.
  it "classifies persisted provider auth expiration as retryable when another provider is available" do
    fail_run!(agent_outcome: "turn_failed")
    run.update!(agent_provider: "codex")
    persist_auth_expiry!

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("provider_auth_expired")
    expect(result.reason).to include("reauthorization")
    expect(result.reason).to include("another provider")
  end

  it "keeps provider auth expiration non-retryable when nothing else is configured" do
    fail_run!(agent_outcome: "turn_failed")
    run.update!(agent_provider: "codex")
    persist_auth_expiry!
    only_codex = [ instance_double(ProviderRouting::Resolver::Candidate, provider: "codex") ]
    allow(ProviderRouting::Resolver).to receive(:call).and_return(only_codex)

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_retryable
    expect(result.classification).to eq("provider_auth_expired")
  end

  # Spending a retry to reach the same refusal is worse than escalating.
  it "keeps provider auth expiration non-retryable when the alternative is also unusable" do
    fail_run!(agent_outcome: "turn_failed")
    run.update!(agent_provider: "codex")
    persist_auth_expiry!
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ state: "auth_error", open: true })

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_retryable
  end

  # Detected from the provider's own diagnostics rather than a persisted
  # classification: the same decision either way, or the two could disagree
  # about whether the same expiry is worth retrying.
  it "classifies Codex token refresh diagnostics as retryable when another provider is available" do
    fail_run!(
      agent_outcome: "turn_failed",
      error_class: "CodexInvocation::Error",
      error_message: "Failed to refresh token: auth error code: token_expired"
    )
    run.update!(agent_provider: "codex")

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("provider_auth_expired")
    expect(result.reason).to include("another provider")
  end

  it "classifies Codex websocket 401 logs as retryable when another provider is available" do
    fail_run!(agent_outcome: "turn_failed")
    run.update!(agent_provider: "codex")
    JobLog.append!(
      run: run,
      chunk: "[codex error] websocket handshake failed: HTTP 401 Unauthorized",
      kind: "system"
    )

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("provider_auth_expired")
  end

  it "does not treat unrelated PR text as provider auth evidence" do
    fail_run!(agent_outcome: "turn_failed", error_class: "CodexInvocation::Error", error_message: "agent turn failed")
    run.update!(
      agent_provider: "codex",
      agent_pr_body: "Document the expired token settings copy."
    )

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("turn_failed")
  end

  it "keeps unrelated transient turn failures retryable" do
    fail_run!(agent_outcome: "turn_failed", error_class: "CodexInvocation::Error", error_message: "temporary upstream failure")
    run.update!(agent_provider: "codex")

    result = described_class.call(workflow: workflow)

    expect(result).to be_retryable
    expect(result.classification).to eq("turn_failed")
  end
end
