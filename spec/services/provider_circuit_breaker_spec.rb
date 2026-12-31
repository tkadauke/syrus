require "rails_helper"

RSpec.describe ProviderCircuitBreaker do
  let_it_be(:user) { Factories.user }
  let(:now) { Time.zone.parse("2026-06-02 12:00:00 UTC") }
  let(:codex_model_decode_failure) do
    "failed to refresh available models: stream disconnected before completion: failed to decode models response: unknown variant `max`, expected none/minimal/low/medium/high/xhigh"
  end

  def failed_agent_run(provider: "codex", job: nil, outcome: "provider_transient", message: "upstream 503 overloaded", model: nil, provider_account: nil)
    job ||= Factories.job_with_run(repository: Factories.repository(user: user))
    run = Run.create!(
      job: job,
      step: job.latest_workflow.first_step,
      trigger_kind: "initial",
      state: "failed",
      agent_provider: provider,
      provider_account: provider_account,
      agent_outcome: outcome,
      model: model || ("gpt-5.5" if message.to_s.include?("gpt-5.5")),
      finished_at: now - 1.minute
    )
    RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: message)
    run
  end

  before do
    described_class.clear_read_cache!
  end

  it "opens when recent transient provider failures span unrelated jobs" do
    5.times do |index|
      failed_agent_run(job: Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 1))
    end

    decision = described_class.call("codex", now: now)

    expect(decision).to be_open
    expect(decision.reason).to eq("repeated upstream error")
    expect(decision.failure_count).to eq(5)
    expect(decision.job_count).to eq(5)
    expect(decision.retry_after).to be_within(1.second).of(now + 9.minutes)
  end

  # Production: a provider outage surfaced as agent outcome server_error
  # across three Jobs, the circuit stayed closed, and the retries spent the
  # Jobs' budgets.
  it "opens when an outage reports server_error across unrelated jobs" do
    jobs = 3.times.map { |index| Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 10) }
    [ 0, 0, 1, 1, 2, 0 ].each do |index|
      failed_agent_run(provider: "claude", job: jobs[index], outcome: "server_error", message: "agent reported server_error")
    end

    decision = described_class.call("claude", now: now)

    expect(decision).to be_open
    expect(decision.job_count).to eq(3)
  end

  it "does not count a session the provider could not find as an outage" do
    3.times do |index|
      job = Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 20)
      2.times { failed_agent_run(provider: "claude", job: job, outcome: "error_during_execution", message: "agent reported error_during_execution") }
    end

    expect(described_class.call("claude", now: now)).not_to be_open
  end

  it "caches logless read-side decisions briefly" do
    5.times do |index|
      failed_agent_run(job: Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 1))
    end

    first = described_class.call("codex", now: now, include_logs: false)
    second = described_class.call("codex", now: now + 1.second, include_logs: false)
    third = described_class.call("codex", now: now + described_class::READ_CACHE_TTL + 1.second, include_logs: false)

    expect(first).to be_open
    expect(second).to equal(first)
    expect(third).to be_open
    expect(third).not_to equal(first)
  end

  it "stays closed when failures are isolated to one job" do
    job = Factories.job_with_run(repository: Factories.repository(user: user))
    5.times { failed_agent_run(job: job) }

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_open
    expect(decision.failure_count).to eq(5)
    expect(decision.job_count).to eq(1)
  end

  it "isolates failures between two accounts for the same provider" do
    user.update!(codex_api_key: "default-key", codex_auth_mode: "api_key")
    first = user.default_provider_account("codex")
    second = ProviderAccount.create!(
      user: user, provider_key: "codex", authentication_kind: "api_key",
      credential_payload: { "codex_auth_mode" => "api_key", "codex_api_key" => "sibling-key" }, position: 1
    )
    5.times do |index|
      failed_agent_run(
        job: Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 100),
        provider_account: first
      )
    end

    expect(described_class.call("codex", now: now, user: user, provider_account: first)).to be_open
    expect(described_class.call("codex", now: now, user: user, provider_account: second)).not_to be_open
  end

  it "closes an account-scoped Codex exhaustion circuit after success on the same account" do
    user.update!(codex_api_key: "default-key", codex_auth_mode: "api_key")
    account = user.default_provider_account("codex")
    run = failed_agent_run(
      provider_account: account,
      outcome: "provider_usage_limit",
      model: "gpt-5.5",
      message: "Codex API error: model gpt-5.5 weekly usage limit exhausted"
    )
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "usage exhausted",
      classified_at: now - 1.minute
    )

    expect(described_class.call("codex", now: now, user: user, provider_account: account)).to be_open

    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      provider_account: account,
      source: "run_success",
      model: "gpt-5.5",
      observed_at: now
    )

    expect(described_class.call("codex", now: now, user: user, provider_account: account)).not_to be_open
  end

  it "does not count GitHub rate_limited log rows or agent tool output as provider faults" do
    5.times do |index|
      run = failed_agent_run(
        job: Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 1),
        outcome: "error",
        message: "verification failed: test timed out; git push upstream temporarily rejected"
      )
      run.update!(step: nil)
      JobLog.append!(run: run, chunk: "GitHub API rate limit hit", kind: "rate_limited")
      JobLog.append!(run: run, chunk: "timeout upstream temporary overloaded", kind: "stdout")
    end

    expect(described_class.call("codex", now: now)).not_to be_open
  end

  it "counts repeated typed server_error outcomes as provider signals" do
    5.times do |index|
      failed_agent_run(
        job: Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 1),
        outcome: "server_error",
        message: "boom"
      )
    end

    expect(described_class.call("codex", now: now, include_logs: false)).to be_open
  end

  it "opens immediately for a single provider usage-limit failure" do
    run = failed_agent_run(
      outcome: "provider_usage_limit",
      model: "gpt-5.5",
      message: "agent reported provider_usage_limit"
    )
    run.run_diagnostic.update!(
      error_message: "Codex API error: model gpt-5.5 weekly usage limit exhausted; check billing"
    )
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "usage exhausted",
      classified_at: now
    )

    decision = described_class.call("codex", now: now)

    expect(decision).to be_open
    expect(decision).to be_usage_limit
    expect(decision.reason).to include("usage limit exhausted")
    expect(decision.model).to eq("gpt-5.5")
    expect(decision.retry_after).to be_within(1.second).of(now + 23.hours + 59.minutes)
  end

  it "does not open from usage-limit diagnostic text on the logless read path without structured classification" do
    run = failed_agent_run(
      outcome: "turn_failed",
      message: "Codex API error: weekly usage limit reached; check billing"
    )
    run.update!(step: nil)

    decision = described_class.call("codex", now: now, include_logs: false)

    expect(decision).not_to be_open
    expect(decision).not_to be_usage_limit
  end

  it "ignores log-only usage-limit prose even when logs are included" do
    run = failed_agent_run(outcome: "turn_failed", message: "agent exited with an error")
    run.update!(step: nil)
    JobLog.append!(run: run, chunk: "Codex API error: you're out of extra usage", kind: "agent_log")

    logless_decision = described_class.call("codex", now: now, include_logs: false)
    logged_decision = described_class.call("codex", now: now, include_logs: true)

    expect(logless_decision).not_to be_usage_limit
    expect(logged_decision).not_to be_open
    expect(logged_decision).not_to be_usage_limit
  end

  it "excludes operator-repaired usage-limit classifications from circuit decisions" do
    run = failed_agent_run(
      outcome: "provider_usage_limit",
      model: "gpt-5.5",
      message: "Codex API error: model gpt-5.5 weekly usage limit exhausted"
    )
    classification = replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "usage exhausted",
      classified_at: now
    )

    expect(described_class.call("codex", now: now)).to be_open

    classification.mark_circuit_repair!(
      status: "false_positive",
      reason: "Codex model-list decode failure was misclassified as quota.",
      user: Factories.user(admin: true)
    )

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_open
    expect(decision).not_to be_usage_limit
  end

  it "excludes operator-repaired provider availability evidence from usage-limit decisions" do
    run = failed_agent_run(outcome: "turn_failed", message: "invoking agent for direct job failed")
    evidence = ProviderAvailabilityEvidence.record_codex_invocation_failure!(
      run: run,
      model: "gpt-5.5",
      message: "provider usage limit exhausted for model gpt-5.5",
      observed_at: now - 1.minute
    )

    expect(described_class.call("codex", now: now)).to be_open

    evidence.mark_circuit_repair!(
      status: "false_positive",
      reason: "Failure came from a bad model-list decode response.",
      user: Factories.user(admin: true)
    )

    expect(described_class.call("codex", now: now)).not_to be_open
  end

  it "closes Codex usage-limit circuit when newer matching success evidence exists" do
    run = failed_agent_run(
      outcome: "provider_usage_limit",
      model: "gpt-5.5",
      message: "Codex API error: model gpt-5.5 weekly usage limit exhausted"
    )
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "usage exhausted",
      classified_at: now - 1.minute
    )
    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "run_success",
      model: "gpt-5.5",
      observed_at: now
    )

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_open
    expect(decision).not_to be_usage_limit
  end

  it "closes transient circuits when newer positive provider evidence exists" do
    5.times do |index|
      failed_agent_run(job: Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 1))
    end

    expect(described_class.call("codex", now: now)).to be_open

    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "operator_circuit_repair",
      observed_at: now
    )

    expect(described_class.call("codex", now: now)).not_to be_open
  end

  it "opens the Claude circuit proactively from usage-probe evidence alone, with no failed Run" do
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      status: "exhausted",
      snapshot: { "session_pct" => 100.0 },
      message: "Claude usage limit has been reached.",
      observed_at: now - 1.minute
    )

    decision = described_class.call("claude", now: now)

    expect(decision).to be_open
    expect(decision).to be_usage_limit
  end

  it "closes the Claude usage-limit circuit once newer available probe evidence exists" do
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      status: "exhausted",
      snapshot: { "session_pct" => 100.0 },
      message: "Claude usage limit has been reached.",
      observed_at: now - 2.minutes
    )
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      status: "available",
      snapshot: { "session_pct" => 5.0 },
      message: "Claude usage snapshot refreshed.",
      observed_at: now - 1.minute
    )

    expect(described_class.call("claude", now: now)).not_to be_open
  end

  it "suppresses stale Codex usage-limit runs with inconclusive model metadata decode errors" do
    run = failed_agent_run(
      outcome: "turn_failed",
      message: "failed to refresh available models: failed to decode models response: unknown variant `max`, expected one of none/minimal/low/medium/high/xhigh"
    )
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "stale false-positive usage exhausted",
      classified_at: now - 1.minute
    )

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_open
    expect(decision).not_to be_usage_limit
  end

  it "does not open from stale exhausted evidence for Codex model-list decode failures" do
    run = failed_agent_run(
      outcome: "provider_usage_limit",
      message: codex_model_decode_failure
    )
    ProviderAvailabilityEvidence.create!(
      user: user,
      run: run,
      provider: "codex",
      account_id: CodexAccountScope.for_user(user),
      model: "for",
      status: "exhausted",
      source: "codex_invocation_failure",
      observed_at: now - 1.minute,
      details: {
        run_id: run.id,
        agent_outcome: "provider_usage_limit",
        failure_classification: "provider_usage_limit",
        message: codex_model_decode_failure
      }
    )

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_open
    expect(decision).not_to be_usage_limit
    expect(decision.reason).not_to eq("provider usage limit exhausted for model for")
  end

  it "lets later Codex success suppress bogus model-scoped usage evidence" do
    ProviderAvailabilityEvidence.record_codex_invocation_failure!(
      run: failed_agent_run(outcome: "provider_usage_limit", message: "invoking agent for direct job failed"),
      model: "for",
      message: "provider usage limit exhausted for model for",
      observed_at: now - 1.minute
    )
    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "chat_turn_success",
      model: "gpt-5.5",
      observed_at: now
    )

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_open
    expect(decision).not_to be_usage_limit
  end

  it "keeps Codex usage-limit circuit open when success evidence is for a different model" do
    run = failed_agent_run(
      outcome: "provider_usage_limit",
      model: "gpt-5.5",
      message: "Codex API error: model gpt-5.5 weekly usage limit exhausted"
    )
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "usage exhausted",
      classified_at: now - 1.minute
    )
    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "chat_turn_success",
      model: "gpt-5.4",
      observed_at: now
    )

    decision = described_class.call("codex", now: now)

    expect(decision).to be_open
    expect(decision).to be_usage_limit
    expect(decision.model).to eq("gpt-5.5")
  end

  it "uses known usage reset times and closes once that reset has passed" do
    run = failed_agent_run(
      provider: "claude",
      outcome: "provider_usage_limit",
      model: "claude-sonnet-4",
      message: "You're out of extra usage · resets 7am (America/New_York)"
    )
    run.update!(
      finished_at: Time.zone.parse("2026-08-01 08:30:00 UTC"),
      artifacts: { ProviderQuotaReset::ARTIFACT_KEY => Time.zone.parse("2026-08-01 11:00:00 UTC").iso8601 }
    )
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "usage exhausted",
      classified_at: run.finished_at
    )

    open_decision = described_class.call("claude", now: Time.zone.parse("2026-08-01 10:00:00 UTC"))
    closed_decision = described_class.call("claude", now: Time.zone.parse("2026-08-01 11:06:00 UTC"))

    expect(open_decision).to be_open
    expect(open_decision.retry_after).to eq(Time.zone.parse("2026-08-01 11:05:00 UTC"))
    expect(closed_decision).not_to be_open
  end

  it "does not open usage exhaustion from non-agentic grader output or stale classifications" do
    job = Factories.job_record(repository: Factories.repository(user: user))
    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", agent_provider: "codex")
    step = Step.create!(workflow: workflow, kind: "grader", position: 0)
    run = Run.create!(
      job: job,
      user: user,
      step: step,
      trigger_kind: "auto_merge",
      state: "failed",
      agent_provider: "codex",
      finished_at: now - 1.minute
    )
    RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: "grader react-tests failed (exit 2)")
    JobLog.append!(run: run, chunk: "shows a red usage-limit warning in the job detail header", kind: "grade_log")
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      confidence: 0.95,
      retryable: false,
      reason: "usage exhausted",
      classified_at: now
    )

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_usage_limit
  end

  it "keeps ordinary 429 rate limits on the existing repeated-failure path" do
    failed_agent_run(outcome: "rate_limited", message: "HTTP 429 too many requests, retry later")

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_open
    expect(decision.failure_count).to eq(1)
  end

  it "does not open provider circuits from repeated 429 diagnostic prose without explicit rate-limit outcomes" do
    5.times do |index|
      failed_agent_run(
        job: Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 1),
        outcome: "turn_failed",
        message: "HTTP 429 too many requests appears in copied logs"
      )
    end

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_open
    expect(decision.failure_count).to eq(0)
  end

  it "does not treat worker deaths as provider degradation" do
    5.times do |index|
      failed_agent_run(
        job: Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 1),
        outcome: "worker_died",
        message: "worker or agent process disappeared during deploy"
      )
    end

    decision = described_class.call("codex", now: now)

    expect(decision).not_to be_open
    expect(decision.failure_count).to eq(0)
  end

  it "does not count stale rate-limit classifications from non-agentic grader failures" do
    5.times do |index|
      job = Factories.job_record(repository: Factories.repository(user: user), issue_number: index + 1)
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", agent_provider: "codex")
      step = Step.create!(workflow: workflow, kind: "grader", position: 0)
      run = Run.create!(
        job: job,
        user: user,
        step: step,
        trigger_kind: "auto_merge",
        state: "failed",
        agent_provider: "codex",
        finished_at: now - 1.minute
      )
      RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: "grader rspec failed (exit 1): ActiveRecord::PendingMigrationError")
      JobLog.append!(run: run, chunk: "work_engine action=schedule_retry_after_rate_limit", kind: "system")
      replace_failure_classification!(
        run,
        classification: "rate_limited",
        confidence: 0.9,
        retryable: true,
        reason: "stale false-positive rate limit",
        classified_at: now
      )
    end

    expect(described_class.call("codex", now: now)).not_to be_open
  end

  it "ignores old transient failures outside the rolling window" do
    5.times do |index|
      run = failed_agent_run(job: Factories.job_with_run(repository: Factories.repository(user: user), issue_number: index + 1))
      run.update!(finished_at: now - 16.minutes, updated_at: now - 16.minutes)
    end

    expect(described_class.call("codex", now: now)).not_to be_open
  end
end
