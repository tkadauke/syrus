class ProviderQuotaReset
  RETRY_BUFFER = 5.minutes
  # Key under Run#artifacts where an adapter records the provider-reported
  # time its exhausted usage window resets (ISO8601).
  ARTIFACT_KEY = "provider_quota_reset_at".freeze

  def self.retry_after_for_run(run, now: Time.current) = new(run, now: now).retry_after

  def initialize(run, now: Time.current)
    @run = run
    @now = now
  end

  def retry_after
    structured_codex_reset || recorded_reset
  end

  private

  attr_reader :run, :now

  def structured_codex_reset
    return unless run&.agent_provider.to_s == "codex"

    reset_at = codex_reset_times.min
    reset_at ? reset_at + RETRY_BUFFER : nil
  end

  def codex_reset_times
    user = run&.user
    snapshot = user&.codex_usage_snapshot || {}
    observed_at = user&.codex_usage_observed_at
    spend_window = snapshot.dig("spend_control", "individual_limit")
    windows = [
      snapshot["primary"],
      snapshot["secondary"],
      spend_window,
      *Array(snapshot["additional_rate_limits"]).flat_map { |entry| [ entry["primary"], entry["secondary"] ] }
    ].compact

    return [ reset_time_for_window(spend_window, observed_at:) ].compact if snapshot.dig("spend_control", "reached") == true

    exhausted = windows.select { |window| exhausted_window?(window) }.filter_map { |window| reset_time_for_window(window, observed_at:) }
    return exhausted if exhausted.present?
    return [] unless snapshot["rate_limit_reached_type"].present?

    windows.filter_map { |window| reset_time_for_window(window, observed_at:) }
  end

  def reset_time_for_window(window, observed_at:)
    return unless window.is_a?(Hash)

    time_from_value(window["reset_at"]) ||
      reset_after_seconds(window["reset_after_seconds"], observed_at: observed_at)
  end

  def exhausted_window?(window)
    remaining = numeric(window["remaining_percent"])
    used = numeric(window["used_percent"])
    remaining.present? ? remaining <= 0.0 : used.present? && used >= 100.0
  end

  def recorded_reset
    reset_at = time_from_value(run&.artifacts.to_h[ARTIFACT_KEY])
    reset_at ? reset_at + RETRY_BUFFER : nil
  end

  def time_from_value(value)
    return value.to_time if value.respond_to?(:to_time) && !value.is_a?(String)
    return Time.zone.at(value) if value.is_a?(Numeric)
    return if value.blank?

    Time.zone.parse(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  def reset_after_seconds(value, observed_at:)
    return if value.blank? || observed_at.blank?

    observed_at + value.to_f.seconds
  end

  def numeric(value)
    Float(value)
  rescue ArgumentError, TypeError
    nil
  end
end
