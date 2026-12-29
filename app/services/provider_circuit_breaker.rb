class ProviderCircuitBreaker
  WINDOW = 15.minutes
  OPEN_FOR = 10.minutes
  USAGE_LIMIT_WINDOW = 24.hours
  USAGE_LIMIT_OPEN_FOR = 24.hours
  READ_CACHE_TTL = 30.seconds
  USAGE_LIMIT_EVIDENCE_SCAN_LIMIT = 100
  USAGE_LIMIT_FAILED_RUN_SCAN_LIMIT = 50
  MIN_FAILURES = 5
  MIN_UNRELATED_JOBS = 3
  REPEAT_SIGNATURE_THRESHOLD = 3
  @read_cache_mutex = Mutex.new
  @read_cache = {}

  # `server_error` is what the agent reports when its provider answers 5xx --
  # an outage. Missing here, a burst of them across jobs never opened the
  # circuit, so every retry during the outage was charged to the Jobs' retry
  # budgets and two Jobs ran out and failed.
  RETRYABLE_OUTCOMES = %w[
    provider_transient
    rate_limited
    rate_limit
    server_error
  ].freeze

  Decision = Data.define(:provider, :open, :reason, :retry_after, :failure_count, :job_count, :signature, :model, :usage_limit, :evidence) do
    def initialize(provider:, open:, reason:, retry_after:, failure_count:, job_count:, signature:, model: nil, usage_limit: false, evidence: nil)
      super
    end

    def open? = open
    def usage_limit? = usage_limit

    def as_json(*)
      {
        provider: provider,
        open: open?,
        reason: reason,
        retry_after: retry_after&.iso8601,
        failure_count: failure_count,
        job_count: job_count,
        signature: signature,
        model: model,
        usage_limit: usage_limit?,
        evidence: evidence
      }
    end
  end

  FailureSignal = Data.define(:run, :signature, :retryable)
  UsageLimitSignal = Data.define(:run, :signature, :model, :evidence)

  def self.call(provider, now: Time.current, include_logs: true, user: nil, provider_account: nil, batch: nil)
    if batch
      return new(provider, now:, include_logs:, user:, provider_account:, batch:).call
    end

    return new(provider, now: now, include_logs: include_logs, user: user, provider_account: provider_account).call if include_logs

    cache_key = [ provider.to_s, user&.id, provider_account&.id ]
    fetch_read_cache(cache_key, now: now) do
      new(provider, now: now, include_logs: include_logs, user: user, provider_account: provider_account).call
    end
  end

  def self.open?(provider, now: Time.current) = call(provider, now: now).open?

  def self.open_circuits(now: Time.current, include_logs: true)
    User.agent_providers.filter_map do |provider|
      decision = call(provider, now: now, include_logs: include_logs)
      decision if decision.open?
    end
  end

  def self.clear_read_cache!
    @read_cache_mutex.synchronize { @read_cache = {} }
  end

  def self.fetch_read_cache(provider, now:)
    entry = @read_cache_mutex.synchronize do
      cached = @read_cache[provider]
      cached if cached && cached[:expires_at] > now
    end
    return entry[:value] if entry

    value = yield
    @read_cache_mutex.synchronize do
      @read_cache[provider] = { value: value, expires_at: now + READ_CACHE_TTL }
    end
    value
  end

  def initialize(provider, now: Time.current, include_logs: true, user: nil, provider_account: nil, batch: nil)
    @batch = batch
    @provider = provider.to_s
    @now = now
    @include_logs = include_logs
    @user = user
    @provider_account = provider_account
  end

  def call
    usage_signal = usage_limit_signals.first
    if usage_signal
      return open_usage_limit(usage_signal)
    end

    signals = failure_signals
    return closed(signals) if signals.size < MIN_FAILURES

    job_count = signals.map { |signal| signal.run.job_id }.uniq.size
    return closed(signals, job_count: job_count) if job_count < MIN_UNRELATED_JOBS

    repeated_signature, repeated_count = repeated_signature(signals)
    if repeated_signature && repeated_count >= REPEAT_SIGNATURE_THRESHOLD
      return open(signals, job_count: job_count, reason: "repeated upstream error", signature: repeated_signature)
    end

    open(signals, job_count: job_count, reason: "provider transient failures")
  end

  private

  attr_reader :provider, :now, :user, :provider_account

  def closed(signals, job_count: nil)
    Decision.new(
      provider: provider,
      open: false,
      reason: nil,
      retry_after: nil,
      failure_count: signals.count,
      job_count: job_count || signals.map { |signal| signal.run.job_id }.uniq.size,
      signature: nil,
      model: nil,
      usage_limit: false,
      evidence: nil
    )
  end

  def open(signals, job_count:, reason:, signature: nil)
    latest_finished_at = signals.map { |signal| signal.run.finished_at || signal.run.updated_at }.compact.max || now
    Decision.new(
      provider: provider,
      open: true,
      reason: reason,
      retry_after: latest_finished_at + OPEN_FOR,
      failure_count: signals.count,
      job_count: job_count,
      signature: signature,
      model: nil,
      usage_limit: false,
      evidence: latest_provider_evidence_payload
    )
  end

  def open_usage_limit(signal)
    latest_finished_at = signal.run ? (signal.run.finished_at || signal.run.updated_at || now) : (signal.evidence&.observed_at || now)
    retry_after = signal.run ? ProviderQuotaReset.retry_after_for_run(signal.run, now: now) : nil
    retry_after ||= latest_finished_at + USAGE_LIMIT_OPEN_FOR
    Decision.new(
      provider: provider,
      open: true,
      reason: signal.model.present? ? "provider usage limit exhausted for model #{signal.model}" : "provider usage limit exhausted; model unknown, failing closed for provider",
      retry_after: retry_after,
      failure_count: 1,
      job_count: 1,
      signature: signal.signature,
      model: signal.model,
      usage_limit: true,
      evidence: usage_signal_summary(signal) || latest_provider_evidence_payload
    )
  end

  def failure_signals
    recent_failed_runs.filter_map do |run|
      next if run.run_failure_classification&.repaired_for_circuit?
      next if positive_provider_evidence_after?(run)

      signal = FailureSignal.new(run: run, signature: signature_for(run), retryable: retryable?(run))
      signal if signal.retryable
    end
  end

  def recent_failed_runs
    return @batch.recent_failures_for(provider_account) if @batch

    scope = Run
       .select(:id, :job_id, :user_id, :provider_account_id, :step_id, :agent_provider, :agent_outcome, :state, :finished_at, :updated_at, :model, :artifacts)
       .includes(:run_diagnostic, :run_failure_classification)
       .where(state: "failed", agent_provider: provider)
       .where("runs.finished_at >= ?", now - WINDOW)
    scope = scope.where(user_id: user.id) if user
    scope = scope.where(provider_account_id: provider_account.id) if provider_account
    scope
  end

  def usage_limit_signals
    current_usage_limit_evidence&.then do |evidence|
      return [
        UsageLimitSignal.new(
          run: evidence.run,
          signature: evidence.source,
          model: evidence.model,
          evidence: evidence
        )
      ]
    end

    usage_limit_failed_runs.filter_map do |run|
      next if run.run_failure_classification&.repaired_for_circuit?

      text = diagnostic_text(run)
      next unless usage_limit?(run, text)
      retry_after = ProviderQuotaReset.retry_after_for_run(run, now: now)
      next if retry_after && retry_after <= now
      model = ProviderUsageLimit.extract_model(text, run: run)
      next if agent_provider_class&.suppress_usage_limit_run?(run, model: model, observed_at: run.finished_at || run.updated_at || now)

      UsageLimitSignal.new(
        run: run,
        signature: signature_for(run),
        model: model,
        evidence: nil
      )
    end
  end

  def current_usage_limit_evidence
    if @batch
      rows = @batch.evidence_for(provider, provider_account:)
      return rows.detect do |row|
        next unless row.status == "exhausted" && row.repair_status.nil? && row.observed_at >= now - USAGE_LIMIT_WINDOW
        next if false_positive_evidence?(row)

        any_model = row.model.blank? || (provider == "codex" && ProviderUsageLimit.suspicious_model?(row.model))
        rows.none? do |positive|
          positive.positive? && positive.observed_at > row.observed_at &&
            (any_model || positive.model.nil? || positive.model == row.model)
        end
      end
    end

    scope = ProviderAvailabilityEvidence
      .where(provider: provider, status: "exhausted")
      .unrepaired_for_circuit
      .where("observed_at >= ?", now - USAGE_LIMIT_WINDOW)
      .recent
      .limit(USAGE_LIMIT_EVIDENCE_SCAN_LIMIT)
    scope = scope.where(user_id: user.id) if user
    scope = scope.where(account_id: provider_account.public_id) if provider_account
    scope.detect do |evidence|
        next false if false_positive_evidence?(evidence)

        !ProviderAvailabilityEvidence.suppressed_by_positive_after?(
          user: evidence.user,
          provider: provider,
          account_id: evidence.account_id,
          model: evidence.model,
          observed_at: evidence.observed_at
        )
      end
  end

  def false_positive_evidence?(evidence)
    agent_provider_class&.false_positive_evidence?(evidence) || false
  end

  def usage_limit_failed_runs
    return @batch.usage_limit_runs_for(provider, provider_account:).first(USAGE_LIMIT_FAILED_RUN_SCAN_LIMIT) if @batch

    relation = Run
      .select(:id, :job_id, :user_id, :provider_account_id, :step_id, :agent_provider, :agent_outcome, :state, :finished_at, :updated_at, :model, :artifacts)
      .where(state: "failed", agent_provider: provider)
      .where("runs.finished_at >= ?", now - USAGE_LIMIT_WINDOW)
    relation = relation.where(user_id: user.id) if user
    relation = relation.where(provider_account_id: provider_account.id) if provider_account

    relation
      .includes(:run_diagnostic, :run_failure_classification, :step)
      .left_joins(:run_failure_classification)
      .where(
        "runs.agent_outcome = ? OR run_failure_classifications.classification = ?",
        ProviderUsageLimit::OUTCOME,
        ProviderUsageLimit::CLASSIFICATION
      )
      .order(finished_at: :desc, updated_at: :desc)
      .limit(USAGE_LIMIT_FAILED_RUN_SCAN_LIMIT)
  end

  def usage_limit?(run, text)
    ProviderUsageLimit.for_run?(run, text)
  end

  def retryable?(run)
    return false if run.run_failure_classification&.repaired_for_circuit?
    return false if positive_provider_evidence_after?(run)

    # Typed outcomes only. Untyped catch-alls (turn_failed, error_during_execution)
    # and free text from logs or tool output are never provider evidence.
    return true if RETRYABLE_OUTCOMES.include?(run.agent_outcome.to_s)

    ProviderRateLimitEvidence.direct?(run)
  end

  def diagnostic_text(run)
    [
      run.agent_outcome,
      run.run_failure_classification&.classification,
      run.run_diagnostic&.error_class,
      run.run_diagnostic&.error_message,
      include_logs? ? recent_log_text(run) : nil
    ].compact.join(" ")
  end

  def signature_for(run)
    raw = [
      run.agent_outcome,
      run.run_failure_classification&.classification,
      run.run_diagnostic&.error_class,
      run.run_diagnostic&.error_message,
      include_logs? ? recent_log_text(run) : nil
    ].compact.join(": ")
    normalized = raw.downcase
                    .gsub(%r{https?://\S+}, "<url>")
                    .gsub(/\b[0-9a-f]{8,}\b/, "<hex>")
                    .gsub(/\b\d+\b/, "<num>")
                    .squish
    normalized.presence || "unknown transient failure"
  end

  def repeated_signature(signals)
    signals.group_by(&:signature)
           .max_by { |_signature, grouped| grouped.size }
           &.then { |signature, grouped| [ signature, grouped.size ] }
  end

  def recent_log_text(run)
    run.job_logs.reorder(sequence: :desc).limit(5).pluck(:chunk).join(" ")
  end

  def positive_provider_evidence_after?(run)
    observed_at = run.finished_at || run.updated_at
    return false unless observed_at

    if @batch
      return @batch.evidence_for(provider, provider_account:).any? { |row| row.positive? && row.observed_at > observed_at }
    end

    account_id = run.provider_account&.public_id
    account_id ||= CodexAccountScope.for_user(run.user) if provider == "codex"
    ProviderAvailabilityEvidence
      .where(user_id: run.user_id, provider: provider, account_id: account_id)
      .positive
      .where("observed_at > ?", observed_at)
      .exists?
  end

  def include_logs?
    @include_logs
  end

  def latest_provider_evidence_payload
    return @batch.evidence_for(provider, provider_account:).first(100).map(&:summary) if @batch

    ProviderAvailabilityEvidence.latest_positive_negative_for_provider(provider)
  end

  def usage_signal_summary(signal)
    return signal.evidence.summary if signal.evidence
    return unless signal.run

    {
      status: "exhausted",
      source: "failed_run",
      observed_at: (signal.run.finished_at || signal.run.updated_at)&.iso8601,
      provider: provider,
      account_id: agent_provider_class&.usage_signal_account_id(signal.run.user),
      model: signal.model,
      run_id: signal.run.id
    }.tap do |payload|
      payload[:repair] = signal.run.run_failure_classification&.repair_summary
    end.compact
  end

  def agent_provider_class
    @agent_provider_class ||= AgentProviders.for(provider)
  rescue AgentProviders::ConfigurationError
    nil
  end
end
