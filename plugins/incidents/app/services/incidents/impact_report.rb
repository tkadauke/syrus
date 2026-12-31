module Incidents
  class ImpactReport
    def initialize
      @episodes = []
    end

    def add(record, intervals, areas, recurring)
      intervals.each_with_index do |interval, index|
        start = instant(interval[:started_at])
        finish = instant(interval[:impact_ended_at])
        mitigation = instant(interval[:mitigated_at])
        detection = instant(index.zero? ? record.intake&.dig("detected_at") : interval[:detected_at])
        @episodes << {
          id: record.id, level: record.level, areas: areas, recurring: recurring,
          month: start&.utc&.strftime("%Y-%m"), start: start, finish: finish,
          detection: elapsed(start, detection), recovery: elapsed(start, finish),
          mitigation: (elapsed(start, mitigation) unless finish && mitigation && mitigation > finish)
        }
      end
    end

    def payload
      { total: summarize(@episodes), months: groups(:month).reverse, levels: groups(:level),
        areas: @episodes.flat_map { |episode| episode[:areas].map { |name| [ name, episode ] } }
          .group_by(&:first).sort.map { |name, pairs| summarize(pairs.map(&:last)).merge(name: name) } }
    end

    private

    def groups(key)
      @episodes.group_by { |episode| episode[key] }.sort_by { |name, _| name.to_s }
        .map { |name, episodes| summarize(episodes).merge(name: name) }
    end

    def instant(value)
      Time.zone.rfc3339(value) if value.present?
    end

    def elapsed(start, stop)
      stop - start if start && stop && stop >= start
    end

    def summarize(episodes)
      complete = episodes.select { |episode| episode[:recovery] }
      metrics = %i[detection mitigation recovery].to_h do |field|
        samples = episodes.filter_map { |episode| episode[field] }
        [ field, { seconds: samples.any? ? (samples.sum / samples.length).round : nil, unknown: episodes.size - samples.size } ]
      end
      metrics.merge(incidents: episodes.pluck(:id).uniq.size, episodes: episodes.size,
        recurrences: episodes.select { |episode| episode[:recurring] }.pluck(:id).uniq.size,
        impact: complete.any? ? union_seconds(complete) : nil)
    end

    def union_seconds(episodes)
      edge = nil
      episodes.sort_by { |episode| episode[:start] }.sum do |episode|
        start = [ edge, episode[:start] ].compact.max
        edge = [ start, episode[:finish] ].max
        edge - start
      end.round
    end
  end
end
