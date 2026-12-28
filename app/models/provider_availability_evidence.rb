class ProviderAvailabilityEvidence < ApplicationRecord
  CIRCUIT_REPAIR_STATUSES = %w[false_positive inconclusive transient].freeze

  STATUSES = %w[
    available
    exhausted
    warning
    rate_limited
    probe_inconclusive
    probe_unavailable
    auth_error
    unsupported
    model_unsupported
  ].freeze

  POSITIVE_STATUSES = %w[available].freeze
  # model_unsupported is negative for the same reason auth_error is: the
  # provider will refuse every request until something is reconfigured, so
  # routing has to treat it as unavailable and move on rather than keep
  # feeding it work. ("unsupported" above is a probe status -- it means the
  # provider has no usage probe, not that a model was refused.)
  NEGATIVE_STATUSES = %w[exhausted warning rate_limited auth_error model_unsupported].freeze
  PROBE_SOURCES = %w[usage_probe].freeze

  belongs_to :user
  belongs_to :run, optional: true
  belongs_to :chat_session, optional: true
  belongs_to :chat_message, optional: true
  belongs_to :repaired_by_user, class_name: "User", optional: true

  validates :provider, presence: true
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :source, presence: true
  validates :observed_at, presence: true
  validates :repair_status, inclusion: { in: CIRCUIT_REPAIR_STATUSES }, allow_nil: true

  normalizes :provider, :account_id, :model, :status, :source, with: ->(value) { value.to_s.strip.presence }

  scope :recent, -> { order(observed_at: :desc, id: :desc) }
  scope :positive, -> { where(status: POSITIVE_STATUSES) }
  scope :negative, -> { where(status: NEGATIVE_STATUSES) }
  scope :unrepaired_for_circuit, -> { where(repair_status: nil) }
  scope :for_scope, ->(user:, provider:, account_id: nil, model: nil) {
    scope = where(user: user, provider: provider.to_s)
    scope = scope.where(account_id: account_id.to_s) if account_id.present?
    scope.where(model: matching_models_for(model))
  }

  def self.record_codex_success!(user:, source:, provider_account: nil, model: nil, run: nil, chat_session: nil, chat_message: nil, observed_at: Time.current, details: {})
    provider_account ||= run&.provider_account || chat_session&.provider_session_metadata&.provider_account || user.default_provider_account("codex")
    account_id = provider_account&.public_id || CodexAccountScope.for_user(user)
    evidence = create!(
      user: user,
      run: run,
      chat_session: chat_session,
      chat_message: chat_message,
      provider: "codex",
      account_id: account_id,
      model: model.presence || codex_configured_model,
      status: "available",
      source: source,
      credential_generation: provider_account&.credential_generation,
      observed_at: observed_at,
      details: sanitized_details(details)
    )
    clear_codex_usage_cache_after_success!(user, evidence) if provider_account.nil? || provider_account.default?
    clear_override_if_codex_recovered!(user, details, provider_account: provider_account)
    App::ProviderAvailability.clear_cache!(user: user, provider: "codex")
    evidence
  end

  def self.codex_configured_model
    provider = ChatProviders.for("codex")
    provider.configured_model if provider.respond_to?(:configured_model)
  rescue ChatProviders::ConfigurationError
    nil
  end

  def self.record_codex_probe!(user:, status:, snapshot:, message:, provider_account: nil, http_status: nil, observed_at: Time.current)
    provider_account ||= user.default_provider_account("codex")
    account_id = provider_account&.public_id || CodexAccountScope.for_user(user)
    evidence = create!(
      user: user,
      provider: "codex",
      account_id: account_id,
      model: nil,
      status: evidence_status_for_probe(status),
      source: "usage_probe",
      credential_generation: provider_account&.credential_generation,
      observed_at: observed_at,
      http_status: http_status,
      details: sanitized_details(
        message: message,
        snapshot: snapshot
      )
    )
    clear_override_if_codex_recovered!(user, snapshot, provider_account: provider_account)
    evidence
  end

  # Unlike record_codex_probe!, ClaudeUsageProbe classifies directly into
  # this model's STATUSES vocabulary (available/warning/exhausted/
  # probe_inconclusive/auth_error/unsupported/probe_unavailable), so no
  # evidence_status_for_probe translation is needed. There is no Claude
  # equivalent of CodexAccountScope, so the migrated default provider account
  # supplies the stable scope for callers that do not pass one explicitly.
  def self.record_claude_probe!(user:, status:, snapshot:, message:, provider_account: nil, http_status: nil, observed_at: Time.current)
    provider_account ||= user.default_provider_account("claude")
    create!(
      user: user,
      provider: "claude",
      account_id: provider_account&.public_id,
      model: nil,
      status: status,
      source: "usage_probe",
      credential_generation: provider_account&.credential_generation,
      observed_at: observed_at,
      http_status: http_status,
      details: sanitized_details(
        message: message,
        snapshot: snapshot
      )
    )
  end

  def self.record_codex_invocation_failure!(run:, status: "exhausted", model: nil, message: nil, observed_at: Time.current)
    record_invocation_usage_limit!(
      run: run,
      status: status,
      model: model,
      message: message,
      observed_at: observed_at
    )
  end

  def self.record_invocation_usage_limit!(run:, status: "exhausted", model: nil, message: nil, observed_at: Time.current)
    return unless run&.user

    provider = run.agent_provider.to_s
    normalized_model = ProviderUsageLimit.extract_model(message, fallback: model, run: run)
    status = "probe_inconclusive" if provider == "codex" && false_positive_codex_usage_limit?(message, model: normalized_model)

    evidence = create!(
      user: run.user,
      run: run,
      provider: provider,
      account_id: invocation_account_id(run),
      model: normalized_model,
      status: status,
      source: "#{provider}_invocation_failure",
      observed_at: observed_at,
      details: sanitized_details(
        run_id: run.id,
        agent_outcome: run.agent_outcome,
        failure_classification: run.run_failure_classification&.classification,
        message: message
      )
    )
    App::ProviderAvailability.clear_cache!(user: run.user, provider: provider)
    evidence
  end

  def self.record_invocation_rate_limit!(run:, message: nil, http_status: nil, observed_at: Time.current)
    return unless run&.user && run.agent_provider.present?

    provider = run.agent_provider.to_s
    evidence = create!(
      user: run.user,
      run: run,
      provider: provider,
      account_id: invocation_account_id(run),
      model: run.model.presence,
      status: "rate_limited",
      source: "#{provider}_invocation_rate_limit",
      observed_at: observed_at,
      http_status: http_status,
      details: sanitized_details(
        run_id: run.id,
        agent_outcome: run.agent_outcome,
        failure_classification: run.run_failure_classification&.classification,
        message: message
      )
    )
    App::ProviderAvailability.clear_cache!(user: run.user, provider: provider)
    evidence
  end

  def self.record_invocation_auth_error!(run:, message: nil, http_status: nil, observed_at: Time.current)
    return unless run&.user && run.agent_provider.present?

    provider = run.agent_provider.to_s
    evidence = create!(
      user: run.user,
      run: run,
      provider: provider,
      account_id: invocation_account_id(run),
      model: nil,
      status: "auth_error",
      source: "#{provider}_invocation_auth_error",
      credential_generation: run.provider_credential_generation,
      observed_at: observed_at,
      http_status: http_status,
      details: sanitized_details(
        run_id: run.id,
        agent_outcome: run.agent_outcome,
        failure_classification: run.run_failure_classification&.classification,
        message: message
      )
    )
    App::ProviderAvailability.clear_cache!(user: run.user, provider: provider)
    evidence
  end

  # Recorded when a provider refuses the model it was asked for on an
  # otherwise-healthy account. Scoped to the model, because that is the
  # actionable fact: "switch the model" and "the provider is down" call for
  # very different operator responses.
  def self.record_invocation_model_unsupported!(run:, model: nil, message: nil, http_status: nil, observed_at: Time.current)
    return unless run&.user && run.agent_provider.present?

    provider = run.agent_provider.to_s
    evidence = create!(
      user: run.user,
      run: run,
      provider: provider,
      account_id: invocation_account_id(run),
      model: model.presence,
      status: "model_unsupported",
      source: "#{provider}_invocation_model_unsupported",
      observed_at: observed_at,
      http_status: http_status,
      details: sanitized_details(
        run_id: run.id,
        agent_outcome: run.agent_outcome,
        failure_classification: run.run_failure_classification&.classification,
        message: message
      )
    )
    App::ProviderAvailability.clear_cache!(user: run.user, provider: provider)
    evidence
  end

  def self.false_positive_codex_usage_limit?(message, model: nil)
    ProviderUsageLimit.inconclusive?(message) || (model.present? && ProviderUsageLimit.suspicious_model?(model))
  end

  def self.invocation_account_id(run)
    run.provider_account&.public_id || (run.agent_provider.to_s == "codex" ? CodexAccountScope.for_user(run.user) : nil)
  end

  def superseded_by_credential_recovery?
    account = user.provider_accounts.find_by(provider_key: provider, public_id: account_id)
    return false unless account&.recovered_credential_generation.to_i.positive?

    credential_generation.nil? || credential_generation < account.recovered_credential_generation
  end

  def self.latest_for_scope(user:, provider:, account_id: nil, model: nil)
    for_scope(user: user, provider: provider, account_id: account_id, model: model).recent.first
  end

  def self.latest_positive_after?(user:, provider:, observed_at:, account_id: nil, model: nil)
    matching_positive_scope(user: user, provider: provider, account_id: account_id, model: model)
      .where("observed_at > ?", observed_at)
      .exists?
  end

  def self.suppressed_by_positive_after?(user:, provider:, observed_at:, account_id: nil, model: nil)
    if provider.to_s == "codex" && ProviderUsageLimit.suspicious_model?(model)
      return matching_positive_scope(user: user, provider: provider, account_id: account_id, model: nil, any_model: true)
        .where("observed_at > ?", observed_at)
        .exists?
    end

    latest_positive_after?(
      user: user,
      provider: provider,
      account_id: account_id,
      model: model,
      observed_at: observed_at
    )
  end

  def self.matching_positive_after(user:, provider:, observed_at:, account_id: nil, model: nil)
    matching_positive_scope(user: user, provider: provider, account_id: account_id, model: model)
      .where("observed_at > ?", observed_at)
      .recent
      .first
  end

  def self.latest_positive_negative_for_provider(provider)
    where(provider: provider.to_s)
      .where(status: POSITIVE_STATUSES + NEGATIVE_STATUSES + %w[probe_inconclusive probe_unavailable])
      .recent
      .limit(100)
      .group_by(&:status)
      .values
      .flat_map(&:first)
      .compact
      .sort_by(&:observed_at)
      .reverse
      .map(&:summary)
  end

  def summary
    {
      id: id,
      status: status,
      source: source,
      observed_at: observed_at&.iso8601,
      provider: provider,
      account_id: account_id,
      model: model,
      run_id: run_id,
      chat_session_id: chat_session_id,
      chat_message_id: chat_message_id,
      http_status: http_status,
      credential_generation: credential_generation,
      details: details,
      repair: repair_summary
    }.compact
  end

  def positive? = POSITIVE_STATUSES.include?(status)
  def negative? = NEGATIVE_STATUSES.include?(status)
  def repaired_for_circuit? = repair_status.present?

  def mark_circuit_repair!(status:, reason:, user:)
    update!(
      repair_status: status.to_s,
      repair_reason: reason.to_s,
      repaired_at: Time.current,
      repaired_by_user: user
    )
    App::ProviderAvailability.clear_cache!(user: self.user, provider: provider)
  end

  def repair_summary
    return unless repaired_for_circuit?

    {
      status: repair_status,
      reason: repair_reason,
      repaired_at: repaired_at&.iso8601,
      repaired_by_user_id: repaired_by_user_id
    }.compact
  end

  def self.evidence_status_for_probe(status)
    case status.to_s
    when "ok" then "available"
    when "warning" then "warning"
    when "exhausted" then "exhausted"
    when "auth_error" then "auth_error"
    when "unsupported" then "unsupported"
    when "probe_inconclusive" then "probe_inconclusive"
    else "probe_unavailable"
    end
  end

  def self.matching_models_for(model)
    normalized = model.to_s.strip.presence
    normalized.present? ? [ normalized, nil ] : [ nil ]
  end

  def self.matching_positive_scope(user:, provider:, account_id: nil, model: nil, any_model: false)
    scope = where(user: user, provider: provider.to_s).positive
    scope = scope.where(account_id: account_id.to_s) if account_id.present?
    return scope if any_model

    normalized_model = model.to_s.strip.presence
    normalized_model.present? ? scope.where(model: [ normalized_model, nil ]) : scope
  end

  def self.sanitized_details(value)
    JSON.parse(JSON.generate(value || {})).then { |json| sanitize(json) }
  end

  def self.sanitize(value)
    case value
    when Hash
      value.each_with_object({}) do |(key, raw), memo|
        key = key.to_s
        next if key.match?(/token|secret|authorization|api[_-]?key|auth_json/i)

        memo[key] = sanitize(raw)
      end
    when Array
      value.first(20).map { |entry| sanitize(entry) }
    when String
      value.truncate(1_000)
    else
      value
    end
  end

  def self.clear_codex_usage_cache_after_success!(user, evidence)
    return unless user.codex_usage_status == "exhausted"

    user.update!(
      codex_usage_status: "ok",
      codex_usage_observed_at: evidence.observed_at,
      codex_usage_snapshot: {
        "source" => evidence.source,
        "status" => "available",
        "observed_at" => evidence.observed_at.iso8601,
        "model" => evidence.model,
        "account_id" => evidence.account_id
      }.compact
    )
  end

  def self.clear_override_if_codex_recovered!(user, payload, provider_account: nil)
    payload = payload.to_h
    remaining = payload["remaining_percent"] || payload[:remaining_percent]
    return unless user.provider_availability_recovered?("codex", remaining_percent: remaining)
    return unless user.clear_provider_availability_override!("codex", provider_account: provider_account)

    ProviderAvailabilityWakeup.call(provider: "codex", user: user, provider_account: provider_account)
  end
end
