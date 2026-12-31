require "rails_helper"

RSpec.describe App::ProviderAvailability do
  let(:now) { Time.zone.parse("2026-07-31 12:00:00 UTC") }
  let(:user) { Factories.user }
  let(:codex_model_decode_failure) do
    "failed to refresh available models: stream disconnected before completion: failed to decode models response: unknown variant `max`, expected none/minimal/low/medium/high/xhigh"
  end

  before do
    Rails.cache.clear
    described_class.clear_cache!
    Current.provider_availability_cache = nil
  end

  def failed_run(provider:, owner: user, outcome: "provider_usage_limit", message: "model gpt-5.5 weekly usage limit exhausted", step_kind: nil, classification: nil, model: nil)
    job = Factories.job_with_run(repository: Factories.repository(user: owner), user: owner, agent_provider: provider)
    step = if outcome == "rate_limited" && step_kind.blank?
      nil
    elsif step_kind
      workflow = Workflow.create!(job: job, user: owner, trigger_kind: "auto_merge", agent_provider: provider)
      Step.create!(workflow: workflow, kind: step_kind, position: 0)
    else
      job.latest_workflow.first_step
    end
    run = Run.create!(
      job: job,
      user: owner,
      step: step,
      trigger_kind: "initial",
      state: "failed",
      agent_provider: provider,
      agent_outcome: outcome,
      model: model || ("gpt-5.5" if message.to_s.include?("gpt-5.5")),
      finished_at: now - 1.minute
    )
    RunDiagnostic.create!(run: run, error_class: "ProviderError", error_message: message)
    classification ||= outcome if outcome == "provider_usage_limit"
    if classification
      replace_failure_classification!(
        run,
        classification: classification,
        confidence: 0.95,
        retryable: false,
        reason: "usage exhausted",
        classified_at: now
      )
    end
    run
  end

  it "forces the recency-aware latest-provider-run index on MySQL" do
    allow(ActiveRecord::Base.connection).to receive(:adapter_name).and_return("Mysql2")
    scope = Run.where(user_id: user.id, agent_provider: "codex")

    sql = described_class.provider_run_scope_for_latest(scope).to_sql

    expect(sql).to include("FORCE INDEX (idx_runs_user_provider_state_recent)")
  end

  it "finds the latest finished terminal provider run among skewed active and null-finished rows" do
    other_user = Factories.user

    create_provider_run = lambda do |owner:, provider:, state:, finished_at:, updated_at: nil|
      job = Factories.job_record(
        repository: Factories.repository(user: owner),
        user: owner,
        agent_provider: provider
      )
      effective_updated_at = updated_at || finished_at || now
      Run.create!(
        job: job,
        user: owner,
        trigger_kind: "initial",
        state: state,
        agent_provider: provider,
        finished_at: finished_at,
        updated_at: effective_updated_at
      )
    end

    25.times do |index|
      create_provider_run.call(
        owner: user,
        provider: "codex",
        state: index.even? ? "queued" : "running",
        finished_at: nil,
        updated_at: now + index.minutes
      )
    end
    create_provider_run.call(owner: user, provider: "claude", state: "failed", finished_at: now + 10.minutes)
    create_provider_run.call(owner: other_user, provider: "codex", state: "failed", finished_at: now + 11.minutes)
    create_provider_run.call(owner: user, provider: "codex", state: "cancelled", finished_at: now + 9.minutes)
    older_failed = create_provider_run.call(owner: user, provider: "codex", state: "failed", finished_at: now + 1.minute)
    latest_succeeded = create_provider_run.call(
      owner: user,
      provider: "codex",
      state: "succeeded",
      finished_at: now + 2.minutes,
      updated_at: now + 3.minutes
    )
    same_finished_older_update = create_provider_run.call(
      owner: user,
      provider: "codex",
      state: "failed",
      finished_at: now + 2.minutes,
      updated_at: now + 2.minutes
    )

    latest_id = described_class.latest_terminal_run_id(Run.where(user_id: user.id, agent_provider: "codex"))

    expect(latest_id).to eq(latest_succeeded.id)
    expect(latest_id).not_to eq(older_failed.id)
    expect(latest_id).not_to eq(same_finished_older_update.id)
  end

  it "marks only the exhausted provider for the current user" do
    failed_run(provider: "codex")

    codex = described_class.for_user(user, "codex", now: now)
    claude = described_class.for_user(user, "claude", now: now)

    expect(codex).to include(provider: "codex", state: "exhausted", usage_exhausted: true, model: "gpt-5.5")
    expect(codex[:message]).to include("Codex usage limit reached")
    expect(claude).to be_nil
  end

  it "does not leak another user's exhausted provider state" do
    failed_run(provider: "codex", owner: Factories.user)

    expect(described_class.for_user(user, "codex", now: now)).to be_nil
  end

  it "clears the exhausted marker after the usage-limit window expires" do
    run = failed_run(provider: "codex")
    run.update!(finished_at: now - ProviderCircuitBreaker::USAGE_LIMIT_WINDOW - 1.minute)

    expect(described_class.for_user(user, "codex", now: now)).to be_nil
  end

  it "uses known provider reset times and clears exhausted state after the reset" do
    run = failed_run(
      provider: "claude",
      outcome: "provider_usage_limit",
      message: "You're out of extra usage · resets 7am (America/New_York)"
    )
    run.update!(
      finished_at: Time.zone.parse("2026-08-01 08:30:00 UTC"),
      artifacts: run.artifacts.to_h.merge(ProviderQuotaReset::ARTIFACT_KEY => "2026-08-01T11:00:00Z")
    )

    before_reset = described_class.for_user(user, "claude", now: Time.zone.parse("2026-08-01 10:00:00 UTC"), cached: false)
    after_reset = described_class.for_user(user, "claude", now: Time.zone.parse("2026-08-01 11:06:00 UTC"), cached: false)

    expect(before_reset).to include(state: "exhausted")
    expect(Time.zone.parse(before_reset[:retry_after])).to eq(Time.zone.parse("2026-08-01T11:05:00Z"))
    expect(after_reset).to be_nil
  end

  # Regression: a Claude Run that failed on its usage limit kept Claude
  # exhausted for the full usage window, and every Workflow behind it held,
  # although each usage probe since read the account as available.
  it "lets a later available Claude probe clear a failed Run's usage limit" do
    failed_run(provider: "claude", outcome: "provider_usage_limit", message: "agent reported provider_usage_limit")

    expect(described_class.for_user(user, "claude", now: now, cached: false)).to include(state: "exhausted")

    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      status: "available",
      snapshot: { "weekly_pct" => 0.0, "weekly_reset_minutes" => 2145 },
      message: "Claude usage snapshot refreshed (weekly 0% used).",
      http_status: 200,
      observed_at: now + 5.minutes
    )
    described_class.clear_cache!

    status = described_class.for_user(user, "claude", now: now + 10.minutes, cached: false)

    expect(status).to include(state: "available", usage_exhausted: false)
  end

  it "keeps a Claude usage limit that no later probe has contradicted" do
    failed_run(provider: "claude", outcome: "provider_usage_limit", message: "agent reported provider_usage_limit")
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      status: "available",
      snapshot: { "weekly_pct" => 0.0 },
      message: "Claude usage snapshot refreshed (weekly 0% used).",
      http_status: 200,
      observed_at: now - 10.minutes
    )

    status = described_class.for_user(user, "claude", now: now, cached: false)

    expect(status).to include(state: "exhausted", usage_exhausted: true)
  end

  it "shows exhausted Claude usage from structured probe evidence" do
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      status: "exhausted",
      snapshot: {
        "session_pct" => 100.0,
        "session_reset_minutes" => 60,
        "weekly_pct" => 82.5,
        "weekly_reset_minutes" => 180
      },
      message: "Claude usage limit has been reached.",
      http_status: 200,
      observed_at: now
    )

    status = described_class.for_user(user, "claude", now: now + 10.minutes, cached: false)

    expect(status).to include(
      provider: "claude",
      state: "exhausted",
      open: true,
      usage_exhausted: true
    )
    expect(status[:message]).to include("Claude Code usage limit reached")
    expect(status.dig(:usage, :remaining_percent)).to eq(0.0)
    expect(status.dig(:usage, :windows, "five_hour")).to include(
      label: "5h",
      remaining_percent: 0.0,
      used_percent: 100.0,
      reset_at: (now + 60.minutes).iso8601
    )
    expect(status.dig(:evidence, :current)).to include(status: "exhausted", source: "usage_probe", provider: "claude")
    expect(Time.zone.parse(status[:retry_after])).to eq(now + 65.minutes)
  end

  it "clears exhausted Claude probe evidence after its reset window expires" do
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      status: "exhausted",
      snapshot: { "session_pct" => 100.0, "session_reset_minutes" => 60 },
      message: "Claude usage limit has been reached.",
      observed_at: now
    )

    status = described_class.for_user(user, "claude", now: now + 66.minutes, cached: false)

    expect(status).to include(state: "available", open: false, usage_exhausted: false)
    expect(status.dig(:usage, :status)).to eq("exhausted")
  end

  it "keeps transient circuit state separate from red usage exhaustion" do
    5.times do |index|
      run = failed_run(
        provider: "codex",
        outcome: "provider_transient",
        message: "upstream 503 overloaded",
        owner: user
      )
      run.job.update!(issue_number: index + 100)
    end

    status = described_class.for_user(user, "codex", now: now)

    expect(status).to include(provider: "codex", state: "open", usage_exhausted: false)
    expect(status[:message]).to include("temporarily unavailable")
  end

  it "surfaces expired provider auth as an account-level operator action" do
    run = failed_run(
      provider: "codex",
      outcome: "turn_failed",
      message: "HTTP 401 token_expired: Your access token could not be refreshed. Please sign in again.",
      classification: "provider_auth_expired"
    )
    ProviderAvailabilityEvidence.record_invocation_auth_error!(
      run: run,
      message: "HTTP 401 token_expired: Your access token could not be refreshed. Please sign in again.",
      http_status: 401,
      observed_at: now - 1.minute
    )

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status).to include(
      provider: "codex",
      state: "auth_error",
      open: true,
      usage_exhausted: false,
      retry_after: nil
    )
    expect(status[:message]).to include("Open agent settings")
    expect(status.dig(:evidence, :current)).to include(status: "auth_error", source: "codex_invocation_auth_error", http_status: 401)
  end

  # A provider that refuses its configured model is unusable until something
  # is reconfigured, so availability has to report it open the same way an
  # expired credential does. That is what makes routing fail over instead of
  # feeding every run back into the same refusal.
  it "reports a provider that refused its model as unavailable" do
    run = failed_run(
      provider: "codex",
      outcome: ProviderModelUnsupported::OUTCOME,
      message: "The 'gpt-5.5' model is not supported when using Codex with a ChatGPT account.",
      classification: ProviderModelUnsupported::CLASSIFICATION
    )
    ProviderAvailabilityEvidence.record_invocation_model_unsupported!(
      run: run,
      model: run.model,
      message: "The 'gpt-5.5' model is not supported when using Codex with a ChatGPT account.",
      http_status: 400,
      observed_at: now - 1.minute
    )

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status).to include(
      provider: "codex",
      state: "model_unsupported",
      open: true,
      usage_exhausted: false,
      retry_after: nil
    )
    expect(status[:model]).to eq("gpt-5.5")
    expect(status[:message]).to include("gpt-5.5")
    expect(status.dig(:evidence, :current)).to include(
      status: "model_unsupported", source: "codex_invocation_model_unsupported", http_status: 400
    )
  end

  it "clears a refused-model state after the same model succeeds again" do
    run = failed_run(
      provider: "codex",
      outcome: ProviderModelUnsupported::OUTCOME,
      message: "The 'gpt-5.5' model is not supported when using Codex with a ChatGPT account.",
      classification: ProviderModelUnsupported::CLASSIFICATION
    )
    ProviderAvailabilityEvidence.record_invocation_model_unsupported!(
      run: run,
      message: "The 'gpt-5.5' model is not supported when using Codex with a ChatGPT account.",
      http_status: 400,
      observed_at: now - 2.minutes
    )
    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "chat_turn_success",
      model: "gpt-5.5",
      observed_at: now - 1.minute
    )

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status&.dig(:state)).not_to eq("model_unsupported")
  end

  it "clears expired auth availability after a later successful provider run" do
    run = failed_run(
      provider: "codex",
      outcome: "turn_failed",
      message: "HTTP 401 token_expired: Your access token could not be refreshed. Please sign in again.",
      classification: "provider_auth_expired"
    )
    ProviderAvailabilityEvidence.record_invocation_auth_error!(
      run: run,
      message: "HTTP 401 token_expired: Your access token could not be refreshed. Please sign in again.",
      http_status: 401,
      observed_at: now - 2.minutes
    )
    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "chat_turn_success",
      model: "gpt-5.5",
      observed_at: now - 1.minute
    )

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status).to include(state: "available", open: false, usage_exhausted: false)
    expect(status.dig(:evidence, :current)).to include(status: "available", source: "chat_turn_success")
    expect(status.dig(:evidence, :latest_negative)).to be_nil
  end

  it "does not let an old credential generation resurrect auth failure after recovery" do
    user.update!(codex_auth_mode: "api_key", codex_api_key: "old-key")
    account = user.default_provider_account("codex")
    old_run = failed_run(provider: "codex", outcome: "turn_failed", classification: "provider_auth_expired")
    old_run.update!(provider_account: account, provider_credential_generation: account.credential_generation)

    account.update!(credential_payload: account.credential_payload.merge("codex_api_key" => "new-key"))
    ProviderCredentialRecovery.commit!(user: user, provider: "codex", provider_account: account.reload)
    ProviderAvailabilityEvidence.record_invocation_auth_error!(run: old_run.reload, observed_at: now + 1.minute)

    expect(described_class.for_user(user, "codex", provider_account: account, now: now + 2.minutes, cached: false))
      .to include(state: "available", open: false)
  end

  it "reopens auth failure from the recovered credential generation" do
    user.update!(codex_auth_mode: "api_key", codex_api_key: "old-key")
    account = user.default_provider_account("codex")
    account.update!(credential_payload: account.credential_payload.merge("codex_api_key" => "new-key"))
    ProviderCredentialRecovery.commit!(user: user, provider: "codex", provider_account: account.reload)
    current_run = failed_run(provider: "codex", outcome: "turn_failed", classification: "provider_auth_expired")
    current_run.update!(provider_account: account, provider_credential_generation: account.credential_generation)

    failure_time = Time.current + 1.minute
    ProviderAvailabilityEvidence.record_invocation_auth_error!(run: current_run, observed_at: failure_time)

    expect(described_class.for_user(user, "codex", provider_account: account, now: failure_time + 1.minute, cached: false))
      .to include(state: "auth_error", open: true)
  end

  describe "evidence reads" do
    # Regression: each availability computation found the latest evidence by
    # sorting all of the user's evidence for the provider. A production user
    # with 72,000 rows paid 300 ms a computation, and routing a new Job
    # computes it for each step.
    def evidence_reads
      reads = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        reads << payload[:sql] if payload[:sql].match?(/\ASELECT\b.*\bFROM "provider_availability_evidences"/m)
      end
      yield
      reads.uniq
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it "reads a provider's evidence in index order, with an account and without one" do
      user.update!(codex_auth_mode: "api_key", codex_api_key: "key")
      account = user.default_provider_account("codex")
      ProviderAvailabilityEvidence.create!(user: user, provider: "codex", account_id: account.public_id, model: "gpt-5.5",
                                           status: "available", source: "chat_turn_success", observed_at: now - 1.minute, details: {})

      reads = evidence_reads do
        described_class.for_user(user, "codex", provider_account: account, now: now, cached: false)
        described_class.for_user(user, "codex", now: now, cached: false, resolve_default_account: false)
      end
      sorted = reads.to_h { |sql| [ sql, ActiveRecord::Base.connection.select_rows("EXPLAIN QUERY PLAN #{sql}").map(&:last) ] }
        .select { |_sql, plan| plan.any? { |step| step.include?("TEMP B-TREE FOR ORDER BY") } }

      expect(reads).to include(match(/"account_id" = /))
      expect(sorted).to be_empty, "Sorted evidence rows instead of reading them in index order:\n#{sorted.map { |sql, plan| "#{sql}\n  #{plan.join("\n  ")}" }.join("\n")}"
    end
  end

  it "isolates recovery between default and named provider accounts" do
    user.update!(codex_auth_mode: "api_key", codex_api_key: "default-key")
    default_account = user.default_provider_account("codex")
    named_account = user.provider_accounts.create!(
      provider_key: "codex", position: 1, label: "Named", authentication_kind: "api_key",
      credential_payload: { "codex_auth_mode" => "api_key", "codex_api_key" => "named-key" }
    )
    named_run = failed_run(provider: "codex", outcome: "turn_failed", classification: "provider_auth_expired")
    named_run.update!(provider_account: named_account, provider_credential_generation: named_account.credential_generation)
    ProviderAvailabilityEvidence.record_invocation_auth_error!(run: named_run, observed_at: now - 1.minute)

    ProviderCredentialRecovery.commit!(user: user, provider: "codex", provider_account: default_account)

    expect(described_class.for_user(user, "codex", provider_account: named_account, now: now, cached: false))
      .to include(state: "auth_error")
    expect(described_class.for_user(user, "codex", provider_account: default_account, now: now, cached: false))
      .to include(state: "available")
  end

  it "treats the user's latest provider rate-limit failure as provider-wide until a later success clears it" do
    rate_limited = failed_run(
      provider: "claude",
      outcome: "rate_limited",
      message: "Claude is rate-limited, retry later",
      classification: "rate_limited"
    )

    status = described_class.for_user(user, "claude", now: now, cached: false)

    expect(status).to include(
      provider: "claude",
      state: "rate_limited",
      open: true,
      usage_exhausted: false
    )
    expect(status[:message]).to include("until a later Claude Code run completes without a rate-limit failure")

    later_job = Factories.job_with_run(repository: Factories.repository(user: user), user: user, agent_provider: "claude")
    Run.create!(
      job: later_job,
      user: user,
      step: later_job.latest_workflow.first_step,
      trigger_kind: "initial",
      state: "succeeded",
      agent_provider: "claude",
      finished_at: rate_limited.finished_at + 1.minute
    )

    expect(described_class.for_user(user, "claude", now: now, cached: false)).to be_nil
  end

  # Regression: one Claude usage-limit failure with no reset time in its text
  # held Claude "exhausted" for the whole usage-limit window, while every usage
  # probe since reported 0% used, so routing could not fail over to it.
  it "lets a later available Claude usage probe clear an older usage-limit run failure" do
    failed_run(provider: "claude", message: "Claude usage limit reached")
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      status: "available",
      snapshot: { "weekly_pct" => 0.0, "weekly_reset_minutes" => 600 },
      message: "Claude usage snapshot refreshed (weekly 0% used).",
      http_status: 200,
      observed_at: now
    )

    status = described_class.for_user(user, "claude", now: now + 1.minute, cached: false)

    expect(status).to include(state: "available", open: false, usage_exhausted: false)
  end

  it "keeps a Claude usage-limit run failure that is newer than the last available probe" do
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      status: "available",
      snapshot: { "weekly_pct" => 0.0, "weekly_reset_minutes" => 600 },
      message: "Claude usage snapshot refreshed (weekly 0% used).",
      http_status: 200,
      observed_at: now - 10.minutes
    )
    failed_run(provider: "claude", message: "Claude usage limit reached")

    expect(described_class.for_user(user, "claude", now: now, cached: false)).to include(state: "exhausted")
  end

  it "treats newer Codex run success evidence as superseding older matching usage-limit failures" do
    failed_run(provider: "codex", message: "Codex API error: model gpt-5.5 weekly usage limit exhausted")

    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "run_success",
      model: "gpt-5.5",
      observed_at: now
    )

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status).to include(state: "available", open: false, usage_exhausted: false)
    expect(status.dig(:evidence, :latest_positive)).to include(
      status: "available",
      source: "run_success",
      model: "gpt-5.5"
    )
  end

  it "never extracts an exhausted model from message prose" do
    expect(ProviderUsageLimit.extract_model("invoking agent for direct job failed")).to be_nil
    expect(ProviderUsageLimit.extract_model("provider usage limit exhausted for model gpt-5.5")).to be_nil
    expect(ProviderUsageLimit.extract_model("prose", fallback: "gpt-5.5")).to eq("gpt-5.5")
  end

  it "does not show exhausted Codex availability for model metadata decode failures" do
    failed_run(
      provider: "codex",
      outcome: "turn_failed",
      classification: "provider_usage_limit",
      message: "failed to refresh available models: failed to decode models response: unknown variant `max`, expected one of none/minimal/low/medium/high/xhigh"
    )

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status).to be_nil
  end

  it "does not show exhausted Codex availability for stale exhausted evidence from model-list decode failures" do
    run = failed_run(
      provider: "codex",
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

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status).to be_nil
  end

  it "allows an otherwise admissible queued Codex workflow to create its first Run despite stale false evidence" do
    job = Factories.job_record(
      user: user,
      repository: Factories.repository(user: user),
      state: "open",
      agent_provider: "codex"
    )
    workflow = Workflows::Initial.instantiate(job: job, agent_provider: "codex")
    run = failed_run(
      provider: "codex",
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
      details: { message: codex_model_decode_failure }
    )

    created = StepDispatcher.start_workflow(workflow)

    expect(created).to be_present
    expect(created).to be_queued
    expect(created.agent_provider).to eq("codex")
    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "lets later Codex success suppress bogus model-scoped exhausted evidence" do
    run = failed_run(
      provider: "codex",
      outcome: "provider_usage_limit",
      message: "provider usage limit exhausted for model for"
    )
    ProviderAvailabilityEvidence.record_codex_invocation_failure!(
      run: run,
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

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status).to include(state: "available", open: false, usage_exhausted: false)
    expect(status[:message]).not_to include("model for")
  end

  it "does not let a different Codex model success clear model-specific exhaustion" do
    failed_run(provider: "codex", message: "Codex API error: model gpt-5.5 weekly usage limit exhausted")

    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "chat_turn_success",
      model: "gpt-5.4",
      observed_at: now
    )

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status).to include(state: "exhausted", open: true, usage_exhausted: true, model: "gpt-5.5")
    expect(status.dig(:evidence, :latest_positive)).to include(model: "gpt-5.4")
  end

  it "does not show older positive Codex evidence beside a newer warning probe" do
    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "usage_probe",
      model: nil,
      observed_at: now - 2.minutes,
      details: {
        message: "Codex usage has 46% remaining.",
        snapshot: { "remaining_percent" => 46.0 }
      }
    )
    ProviderAvailabilityEvidence.record_codex_probe!(
      user: user,
      status: "warning",
      snapshot: {
        "remaining_percent" => 18.0,
        "primary" => { "label" => "weekly", "remaining_percent" => 18.0, "used_percent" => 82.0 }
      },
      message: "Codex usage has 18% remaining.",
      observed_at: now
    )
    user.update!(
      codex_usage_status: "warning",
      codex_usage_observed_at: now,
      codex_usage_snapshot: {
        "remaining_percent" => 18.0,
        "primary" => { "label" => "weekly", "remaining_percent" => 18.0, "used_percent" => 82.0 }
      }
    )

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status.dig(:usage, :remaining_percent)).to eq(18.0)
    expect(status.dig(:evidence, :current)).to include(status: "warning")
    expect(status.dig(:evidence, :latest_negative)).to include(status: "warning")
    expect(status.dig(:evidence, :latest_positive)).to be_nil
  end

  it "keeps a provider availability override for low Codex evidence and clears it after measured recovery" do
    user.update!(provider_availability_pause_thresholds: { "codex" => 10 })
    user.override_provider_availability!("codex")
    expect(user.reload.provider_availability_overridden?("codex")).to be(true)

    ProviderAvailabilityEvidence.record_codex_probe!(
      user: user,
      status: "warning",
      snapshot: { "remaining_percent" => 18.0 },
      message: "Codex usage has 18% remaining.",
      observed_at: now
    )

    expect(user.reload.provider_availability_overridden?("codex")).to be(true)

    ProviderAvailabilityEvidence.record_codex_probe!(
      user: user,
      status: "ok",
      snapshot: { "remaining_percent" => 25.0 },
      message: "Codex usage has 25% remaining.",
      observed_at: now + 1.minute
    )

    expect(user.reload.provider_availability_overridden?("codex")).to be(false)
  end

  it "keeps provider availability overrides isolated by account" do
    user.update!(codex_auth_mode: "api_key", codex_api_key: "default-key", provider_availability_pause_thresholds: { "codex" => 10 })
    first = user.default_provider_account("codex")
    second = ProviderAccount.create!(
      user: user,
      provider_key: "codex",
      authentication_kind: "api_key",
      credential_payload: { "codex_auth_mode" => "api_key", "codex_api_key" => "second-key" },
      position: 1
    )
    user.override_provider_availability!("codex", provider_account: first)
    user.override_provider_availability!("codex", provider_account: second)

    ProviderAvailabilityEvidence.record_codex_probe!(
      user: user,
      provider_account: second,
      status: "ok",
      snapshot: { "remaining_percent" => 25.0 },
      message: "Second account recovered.",
      observed_at: now
    )

    expect(user.reload.provider_availability_overridden?("codex", provider_account: first)).to be(true)
    expect(user.provider_availability_overridden?("codex", provider_account: second)).to be(false)
  end

  it "keeps measured low Codex usage even when a later chat turn succeeds" do
    ProviderAvailabilityEvidence.record_codex_probe!(
      user: user,
      status: "warning",
      snapshot: {
        "remaining_percent" => 18.0,
        "primary" => { "label" => "weekly", "remaining_percent" => 18.0, "used_percent" => 82.0 }
      },
      message: "Codex usage has 18% remaining.",
      observed_at: now
    )
    user.update!(
      codex_usage_status: "warning",
      codex_usage_observed_at: now,
      codex_usage_snapshot: {
        "remaining_percent" => 18.0,
        "primary" => { "label" => "weekly", "remaining_percent" => 18.0, "used_percent" => 82.0 }
      }
    )
    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "chat_turn_success",
      model: "gpt-5.5",
      observed_at: now + 1.minute
    )

    status = described_class.for_user(user, "codex", now: now + 1.minute, cached: false)

    expect(status).to include(state: "available", open: false, usage_exhausted: false)
    expect(status.dig(:usage, :status)).to eq("warning")
    expect(status.dig(:usage, :remaining_percent)).to eq(18.0)
    expect(status.dig(:usage, :evidence)).to include(status: "warning", source: "usage_probe")
    expect(status.dig(:evidence, :current)).to include(status: "available", source: "chat_turn_success")
  end

  it "does not show exhausted availability for inconclusive Codex probe evidence" do
    ProviderAvailabilityEvidence.record_codex_probe!(
      user: user,
      status: "probe_inconclusive",
      snapshot: { "http_status" => 429, "error" => "too many requests" },
      message: "Codex usage probe returned HTTP 429.",
      http_status: 429,
      observed_at: now
    )

    status = described_class.for_user(user, "codex", now: now, cached: false)

    expect(status).to include(state: "available", open: false, usage_exhausted: false)
    expect(status.dig(:usage, :evidence)).to include(status: "probe_inconclusive", source: "usage_probe")
  end

  it "does not trust stale rate-limit classifications without direct provider evidence" do
    failed_run(
      provider: "codex",
      outcome: nil,
      classification: "rate_limited",
      message: "grader rspec failed (exit 1): ActiveRecord::PendingMigrationError",
      step_kind: "grader"
    ).tap do |run|
      JobLog.append!(run: run, chunk: "work_engine action=schedule_retry_after_rate_limit", kind: "system")
    end

    expect(described_class.for_user(user, "codex", now: now)).to be_nil
  end

  it "does not show rate-limited availability for diagnostic prose without explicit provider outcome" do
    failed_run(
      provider: "codex",
      outcome: "turn_failed",
      classification: "rate_limited",
      message: "[codex error] HTTP 429 too many requests",
      step_kind: "implement"
    )

    expect(described_class.for_user(user, "codex", now: now)).to be_nil
  end

  it "shows rate-limited availability for explicit provider rate-limit outcomes" do
    failed_run(
      provider: "codex",
      outcome: "rate_limited",
      classification: "rate_limited",
      message: "provider invocation returned a rate-limit outcome",
      step_kind: "implement"
    )

    expect(described_class.for_user(user, "codex", now: now)).to include(
      provider: "codex",
      state: "rate_limited",
      usage_exhausted: false
    )
  end

  it "shows rate-limited availability from explicit invocation evidence" do
    run = failed_run(
      provider: "codex",
      outcome: "turn_failed",
      classification: nil,
      message: "provider invocation failed",
      step_kind: "implement"
    )
    ProviderAvailabilityEvidence.record_invocation_rate_limit!(
      run: run,
      message: "provider returned a structured rate-limit outcome",
      observed_at: now - 1.minute
    )

    expect(described_class.for_user(user, "codex", now: now, cached: false)).to include(
      provider: "codex",
      state: "rate_limited",
      usage_exhausted: false
    )
  end

  it "shows rate-limited availability for classifications backed by explicit rate-limited log kinds" do
    failed_run(
      provider: "codex",
      outcome: "turn_failed",
      classification: "rate_limited",
      message: "provider invocation failed",
      step_kind: "implement"
    ).run_failure_classification.update!(
      classifier_inputs: { "job_log_kinds" => [ "rate_limited" ] }
    )

    expect(described_class.for_user(user, "codex", now: now)).to include(
      provider: "codex",
      state: "rate_limited",
      usage_exhausted: false
    )
  end

  it "includes Codex 5-hour and weekly usage percentages when a usage snapshot exists" do
    user.update!(
      codex_usage_status: "ok",
      codex_usage_observed_at: now,
      codex_usage_snapshot: {
        "remaining_percent" => 16.2,
        "primary" => { "label" => "5h", "remaining_percent" => 58.4, "used_percent" => 41.6, "reset_at" => "2026-07-31T15:00:00Z" },
        "secondary" => { "label" => "weekly", "remaining_percent" => 16.2, "used_percent" => 83.8, "reset_at" => "2026-08-07T12:00:00Z" }
      }
    )

    status = described_class.for_user(user, "codex", now: now)

    expect(status).to include(provider: "codex", state: "available", open: false, usage_exhausted: false)
    expect(status.dig(:usage, :remaining_percent)).to eq(16.2)
    expect(status.dig(:usage, :windows, "five_hour")).to include(
      label: "5h",
      remaining_percent: 58.4
    )
    expect(status.dig(:usage, :windows, "weekly")).to include(
      label: "weekly",
      remaining_percent: 16.2
    )
  end

  it "ignores usage-limit words and stale usage classifications from non-agentic grader runs" do
    failed_run(
      provider: "codex",
      outcome: nil,
      classification: "provider_usage_limit",
      message: "grader react-tests failed (exit 2)",
      step_kind: "grader"
    ).tap do |run|
      JobLog.append!(run: run, chunk: "shows a red usage-limit warning in the job detail header", kind: "grade_log")
    end

    expect(described_class.for_user(user, "codex", now: now)).to be_nil
  end

  it "does not scan job logs while checking provider availability" do
    failed_run(
      provider: "codex",
      outcome: nil,
      classification: nil,
      message: "generic failure"
    ).tap do |run|
      JobLog.append!(run: run, chunk: "model gpt-5.5 weekly usage limit exhausted", kind: "system")
    end

    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      queries << payload[:sql].to_s if payload[:sql].to_s.include?("job_logs")
    end

    status = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.for_user(user, "codex", now: now, cached: false)
    end

    expect(status).to be_nil
    expect(queries).to be_empty
  end

  it "reuses one bounded provider evidence scan for display payloads" do
    ProviderAvailabilityEvidence.record_codex_success!(
      user: user,
      source: "chat_turn_success",
      model: "gpt-5.5",
      observed_at: now - 1.minute
    )
    ProviderAvailabilityEvidence.record_codex_probe!(
      user: user,
      status: "warning",
      snapshot: { "remaining_percent" => 18.0 },
      message: "Codex usage has 18% remaining.",
      observed_at: now
    )
    user.update!(
      codex_usage_status: "warning",
      codex_usage_observed_at: now,
      codex_usage_snapshot: { "remaining_percent" => 18.0 }
    )

    evidence_queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s.tr("`", '"')
      evidence_queries << sql if sql.include?("provider_availability_evidences")
    end

    status = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.for_user(user, "codex", now: now, cached: false)
    end
    expect(status.dig(:usage, :remaining_percent)).to eq(18.0)

    display_queries = evidence_queries.select do |sql|
      sql.include?('"provider_availability_evidences"."user_id"') &&
        sql.include?('"provider_availability_evidences"."provider"') &&
        !sql.include?('"provider_availability_evidences"."status"') &&
        !sql.include?('"provider_availability_evidences"."source"') &&
        sql.match?(/ORDER BY .*observed_at.*DESC.*LIMIT/i)
    end
    expect(display_queries.size).to be <= 1
  end

  it "lets the database optimizer choose the provider run index" do
    queries = []
    subscriber = lambda do |*, payload|
      sql = payload[:sql]
      queries << sql if sql.match?(/FROM ["`]?runs["`]?/i) && !sql.include?("terminal_candidates")
    end
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      described_class.for_user(user, "codex", now: now, cached: false)
    end

    expect(queries).to include(match(/user_id/))
    expect(queries).not_to include(match(/FORCE INDEX/i))
  end

  it "keeps old display evidence in the batched payload" do
    evidence = ProviderAvailabilityEvidence.create!(
      user: user,
      provider: "codex",
      status: "available",
      source: "usage_probe",
      observed_at: now - 8.days,
      details: {}
    )

    availability = described_class.all_for_user(user, now: now).fetch("codex")

    expect(availability).to include(state: "available")
    expect(availability.dig(:evidence, :current, :id)).to eq(evidence.id)
  end

  it "limits batched evidence per provider and status in SQL" do
    rows = 105.times.map do |index|
      {
        user_id: user.id,
        provider: "codex",
        status: "exhausted",
        source: "usage_probe",
        observed_at: now - index.minutes,
        details: {},
        created_at: now,
        updated_at: now
      }
    end
    ProviderAvailabilityEvidence.insert_all!(rows)
    batch = described_class::Batch.new(user: user, providers: [ "codex" ], now: now)

    evidence = batch.evidence_for("codex")

    expect(evidence.count { |row| row.status == "exhausted" }).to eq(described_class::USAGE_LIMIT_EVIDENCE_SCAN_LIMIT)
  end

  it "ranks evidence ids without sorting full evidence payloads" do
    ProviderAvailabilityEvidence.create!(
      user: user,
      provider: "codex",
      status: "available",
      source: "usage_probe",
      observed_at: now,
      details: { "large" => "payload" }
    )
    batch = described_class::Batch.new(user: user, providers: [ "codex" ], now: now)
    queries = []
    callback = lambda do |_name, _started, _finished, _unique_id, payload|
      queries << payload[:sql] if payload[:sql].include?("evidence_rank")
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      batch.evidence_for("codex")
    end

    expect(queries).not_to be_empty
    expect(queries).to all(include("provider_availability_evidences.id"))
    expect(queries).not_to include(a_string_including("provider_availability_evidences.*"))
    expect(queries.size).to be <= 1
  end

  it "limits batched evidence independently for sibling accounts" do
    user.update!(claude_oauth_token: "default-token")
    first = user.default_provider_account("claude")
    sibling = ProviderAccount.create!(
      user: user,
      provider_key: "claude",
      authentication_kind: "claude_oauth_token",
      credential_payload: { "claude_oauth_token" => "sibling-token" },
      position: 1
    )
    selected = ProviderAvailabilityEvidence.create!(
      user: user,
      provider: "claude",
      account_id: first.public_id,
      status: "available",
      source: "usage_probe",
      observed_at: now - 2.days,
      details: {}
    )
    ProviderAvailabilityEvidence.insert_all!(
      105.times.map do |index|
        {
          user_id: user.id,
          provider: "claude",
          account_id: sibling.public_id,
          status: "available",
          source: "usage_probe",
          observed_at: now - index.minutes,
          details: {},
          created_at: now,
          updated_at: now
        }
      end
    )

    batch = described_class::Batch.new(user: user, providers: [ "claude" ], now: now)

    expect(batch.evidence_for("claude", provider_account: first).map(&:id)).to include(selected.id)
  end

  it "uses one index-bounded latest terminal Run lookup per provider" do
    providers = User.agent_providers
    jobs = providers.index_with do |provider|
      Factories.job_record(
        repository: Factories.repository(user: user),
        user: user,
        agent_provider: provider
      )
    end
    rows = providers.flat_map do |provider|
      terminal_rows = %w[succeeded failed].map.with_index do |state, index|
        {
          job_id: jobs.fetch(provider).id,
          user_id: user.id,
          trigger_kind: "initial",
          agent_provider: provider,
          state: state,
          finished_at: now - (index + 1).minutes,
          effective_at: now - (index + 1).minutes,
          created_at: now - (index + 1).minutes,
          updated_at: now - (index + 1).minutes
        }
      end
      non_terminal_rows = 500.times.map do |index|
        {
          job_id: jobs.fetch(provider).id,
          user_id: user.id,
          trigger_kind: "initial",
          agent_provider: provider,
          state: index.even? ? "cancelled" : "skipped",
          finished_at: now + index.minutes,
          effective_at: now + index.minutes,
          created_at: now + index.minutes,
          updated_at: now + index.minutes
        }
      end
      terminal_rows + non_terminal_rows
    end
    Run.insert_all!(rows)

    query_count = lambda do |providers|
      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        queries << payload[:sql] unless payload[:cached] || payload[:name] == "SCHEMA"
      end
      batch = described_class::Batch.new(user: user, providers: providers, now: now)

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        providers.each do |provider|
          batch.evidence_for(provider)
          batch.usage_limit_runs_for(provider)
          expect(batch.latest_terminal_run_for(provider)).to have_attributes(job_id: jobs.fetch(provider).id, state: "succeeded")
        end
      end
      queries
    end

    single_provider = query_count.call(providers.first(1))
    instantiated_runs = 0
    instantiation_callback = lambda do |_name, _started, _finished, _id, payload|
      instantiated_runs += payload[:record_count] if payload[:class_name] == "Run"
    end
    queries = nil
    ActiveSupport::Notifications.subscribed(instantiation_callback, "instantiation.active_record") do
      queries = query_count.call(providers)
    end

    latest_queries = queries.grep(/terminal_state_/i)
    expect(latest_queries).not_to be_empty
    expect(latest_queries.size).to be <= single_provider.grep(/terminal_state_/i).size
    expect(latest_queries).to all(match(/UNION ALL/i))
    expect(latest_queries).to all(match(/LIMIT (?:1|\?)/))
    expect(latest_queries).to all(match(/["`]?state["`]? =/))
    expect(latest_queries).to all(satisfy { |sql| !sql.match?(/["`]?state["`]? IN/i) })
    expect(queries.none? do |sql|
      sql.match?(/ROW_NUMBER/i) && sql.match?(/["`]?state["`]? IN/i)
    end).to be(true)
    expect(instantiated_runs).to be <= providers.size
  end

  it "plans the latest terminal Run lookup from the recency index" do
    relation = Run.where(user_id: user.id, agent_provider: "codex")
      .where(state: "succeeded")
      .where.not(finished_at: nil)
      .order(finished_at: :desc, updated_at: :desc, id: :desc)
      .limit(1)

    plan = ActiveRecord::Base.connection.execute("EXPLAIN QUERY PLAN #{relation.select(:id).to_sql}").to_a.join(" ")

    expect(plan).to match(/idx_runs_user_(?:provider_state|state_provider)_recent/)
    expect(plan).not_to include("USE TEMP B-TREE")
  end

  it "caches provider availability outside the request-local cache" do
    failed_run(provider: "codex")

    first = described_class.for_user(user, "codex", now: now)
    Current.provider_availability_cache = nil

    queries = []
    capture = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/FROM [`"]?(?:runs|provider_availability_evidences)\b/i) }
    second = ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      described_class.for_user(user, "codex", now: now)
    end
    expect(queries).to be_empty

    expect(second).to eq(first)
  end

  it "does not keep stale provider availability in a process-local cache after shared cache is cleared" do
    failed_run(provider: "codex")

    first = described_class.for_user(user, "codex", now: now)
    described_class.clear_cache!(user: user, provider: "codex")
    ProviderAvailabilityEvidence.record_codex_probe!(
      user: user,
      status: "warning",
      snapshot: {
        "remaining_percent" => 18.0,
        "primary" => { "label" => "weekly", "remaining_percent" => 18.0, "used_percent" => 82.0 }
      },
      message: "Codex usage has 18% remaining.",
      observed_at: now + 1.minute
    )
    user.update!(
      codex_usage_status: "warning",
      codex_usage_observed_at: now + 1.minute,
      codex_usage_snapshot: {
        "remaining_percent" => 18.0,
        "primary" => { "label" => "weekly", "remaining_percent" => 18.0, "used_percent" => 82.0 }
      }
    )
    Current.provider_availability_cache = nil

    second = described_class.for_user(user, "codex", now: now + 1.minute)

    expect(first.dig(:usage, :remaining_percent)).to be_nil
    expect(second.dig(:usage, :remaining_percent)).to eq(18.0)
  end

  it "keeps direct and batched availability isolated between sibling accounts" do
    user.update!(claude_oauth_token: "default-token")
    first = user.default_provider_account("claude")
    second = ProviderAccount.create!(
      user: user,
      provider_key: "claude",
      authentication_kind: "claude_oauth_token",
      credential_payload: { "claude_oauth_token" => "second-token" },
      position: 1
    )
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      provider_account: first,
      status: "available",
      snapshot: { "session_pct" => 10.0 },
      message: "Default account is available.",
      observed_at: now
    )
    ProviderAvailabilityEvidence.record_claude_probe!(
      user: user,
      provider_account: second,
      status: "exhausted",
      snapshot: { "session_pct" => 100.0 },
      message: "Second account is exhausted.",
      observed_at: now
    )

    expect(described_class.for_user(user, "claude", provider_account: second, now: now, cached: false)).to include(
      state: "exhausted",
      usage_exhausted: true
    )
    expect(described_class.for_user(user, "claude", now: now, cached: false)).to include(
      state: "available",
      usage_exhausted: false
    )
    expect(described_class.all_for_user(user, now: now).fetch("claude")).to include(
      state: "available",
      usage_exhausted: false
    )
  end
end
