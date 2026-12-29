module DataInvariants
  # The control plane samples shared records. Scrapes only read the cached
  # snapshot, with no per-target, rule, query or violation labels.
  class MetricsSampler
    CACHE_KEY = "data_invariants/metrics/v1".freeze
    HEALTH = %i[checks_due checks_running checks_failed scan_lag_seconds cursor_age_seconds
      violations_open violations_recurring].freeze
    WORK = %w[pages rows bytes query_ms deferrals].freeze

    def self.sample!
      now = Time.current
      due = Check.where(state: "queued", scheduled_at: ..now)
      open = Violation.unresolved
      previous = Violation.where.not(resolved_at: nil).select(:fingerprint)
      values = {
        checks_due: due.count,
        checks_running: Check.where(state: Check::OCCUPIED).count,
        checks_failed: Check.where(state: %w[failed unavailable], finished_at: 5.minutes.ago..).count,
        scan_lag_seconds: now - (due.minimum(:scheduled_at) || now),
        cursor_age_seconds: cursor_age(now),
        violations_open: open.count,
        violations_recurring: open.where(fingerprint: previous).count
      }
      totals = WORK.index_with { 0 }
      Check.where(updated_at: 5.minutes.ago..).in_batches do |batch|
        batch.pluck(:runtime_usage, :failure).each do |usage, failure|
          WORK.each { |key| totals[key] += usage.to_h.fetch(key, 0) }
          totals["deferrals"] += 1 if failure&.fetch("code", nil) == "target_pressure"
        end
      end
      Rails.cache.write(CACHE_KEY, values.merge(totals), expires_in: 5.minutes)
    end

    def self.refresh_gauges!
      sample = Rails.cache.read(CACHE_KEY).to_h
      (HEALTH + WORK).each do |key|
        gauge = Syrus::Host::Metrics.gauge(:"syrus_data_invariants_#{key}")
        value = sample[key]
        Numeric === value ? gauge.set(value) : gauge.clear
      end
    end

    def self.cursor_age(now)
      versions = Rule.where(enabled: true).select(:active_version_id)
      oldest = Check.where(rule_version_id: versions, state: "completed").where.not(trigger_kind: "reconciliation")
        .where.not(cursor_upper: nil).group(:rule_version_id).maximum(:finished_at).values.compact.min
      oldest ? [ now - oldest, 0 ].max : 0
    end
  end
end
