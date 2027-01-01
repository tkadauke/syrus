module Metrics
  class InvariantSampler
    CACHE_KEY = "syrus:metrics:invariant_sample".freeze
    CACHE_TTL = 5.minutes

    def self.declare_metrics!
      Syrus::Metrics.declare do
        gauge :invariant_violations, tags: %i[invariant severity],
              comment: "Open invariant violation episodes (GLOBAL -- aggregate with max by, never sum)"
        gauge :invariant_violation_oldest_age_seconds, tags: %i[invariant severity],
              comment: "Seconds since first detection of the oldest open episode, 0 when none (GLOBAL -- aggregate with max by, never sum)"
      end
    end
    declare_metrics!
    Syrus::Metrics.register_sampler(self)

    def self.sample!
      groups = InvariantViolation.open.group(:invariant_key, :severity)
        .select(:invariant_key, :severity, "COUNT(*) AS episodes", "MIN(first_detected_at) AS first_detected_at")
      sample = groups.to_h do |group|
        [ [ group.invariant_key, group.severity ], [ group.episodes, group.first_detected_at ] ]
      end
      Rails.cache.write(CACHE_KEY, sample, expires_in: CACHE_TTL)
    end

    def self.refresh_gauges!
      sample = Rails.cache.read(CACHE_KEY)
      counts = Syrus::Metrics.gauge(:syrus_invariant_violations)
      ages = Syrus::Metrics.gauge(:syrus_invariant_violation_oldest_age_seconds)
      # An expired sample must not look like a successful check with no violations.
      if sample.nil?
        [ counts, ages ].each do |gauge|
          gauge.samples.each { |tags, _| gauge.clear(tags: tags) }
        end
        return false
      end

      now = Time.current
      Invariants.keys.product(Invariants::SEVERITIES).each do |key, severity|
        tags = { invariant: key, severity: severity }
        count, oldest = sample[[ key, severity ]]
        counts.set(count || 0, tags: tags)
        ages.set(oldest ? [ (now - oldest).to_i, 0 ].max : 0, tags: tags)
      end
      true
    end
  end
end
