module SyrusDev
  # The admin invariant-violations page: open episodes with their evidence,
  # recently resolved ones, and -- for invariants that count sightings over a
  # rolling window instead of checking current state -- whether the sighting
  # is happening now or is an old, already-repaired incident the window has
  # not yet aged out.
  #
  # Not a filterable list: it is the open set (normally a handful of rows)
  # plus a bounded tail of resolved episodes, so there is no FilterBar and no
  # SmartFolder persistence.
  class InvariantViolationsPayload
    RESOLVED_LIMIT = 50
    # The monitor runs every 15 minutes; a sighting newer than two runs is
    # treated as still happening.
    LIVE_SIGHTING_WINDOW = 30.minutes
    REPAIR_STATES = { "succeeded" => "repaired", "failed" => "repair_failed", "skipped" => "repair_skipped" }.freeze

    def initialize(now: Time.current, resolved_limit: RESOLVED_LIMIT)
      @now = now
      @resolved_limit = resolved_limit
    end

    def as_json(*)
      catalog = Syrus::Host::Invariants.catalog.index_by { |entry| entry[:key] }
      open = Syrus::Host::Invariants.open_violations
      events_by_id = Syrus::Host::Invariants.reconciler_events(open.flat_map { |violation| sample_event_ids(violation) }).index_by { |event| event[:id] }

      {
        generated_at: now.iso8601,
        live_sighting_seconds: LIVE_SIGHTING_WINDOW.to_i,
        invariants: catalog.values,
        open: open.map { |violation| present(violation, catalog, events_by_id) },
        resolved: Syrus::Host::Invariants.resolved_violations(limit: resolved_limit).map { |violation| present(violation, catalog, {}) }
      }
    end

    private

    attr_reader :now, :resolved_limit

    def present(violation, catalog, events_by_id)
      entry = catalog[violation[:invariant]]
      window = entry&.dig(:window_seconds)
      events = sample_event_ids(violation).filter_map { |id| events_by_id[id] }.map { |event| present_event(event) }
      violation.merge(
        title: entry&.dig(:title) || violation[:invariant],
        window_seconds: window,
        sighting: window ? sighting(violation, window, events) : nil,
        sample_events: events
      )
    end

    def sighting(violation, window, events)
      last_seen = parse_time(violation[:details]["last_seen_at"]) || parse_time(violation[:since]) || parse_time(violation[:last_detected_at])
      age = last_seen ? (now - last_seen).to_i : nil
      latest_repair = events.find { |event| event[:event_type] == "repair_executed" }
      {
        freshness: age && age > LIVE_SIGHTING_WINDOW ? "historical" : "happening_now",
        last_seen_at: last_seen&.iso8601,
        age_seconds: age,
        count: violation[:details]["count"],
        clears_at: last_seen && (last_seen + window).iso8601,
        repair: latest_repair ? REPAIR_STATES.fetch(latest_repair[:repair_status].to_s, "unknown") : "unknown"
      }
    end

    def present_event(event)
      details = event[:details].to_h
      affected = details["affected_ids"].to_h
      work_unit_ids = Array(affected["work_unit_ids"]) + Array(details["work_unit_id"])
      work_unit_ids << details["target_id"] if details["target_type"] == "WorkUnit"
      event.except(:details).merge(
        work_unit_ids: work_unit_ids.compact.map(&:to_i).uniq.sort,
        affected_ids: affected
      )
    end

    def sample_event_ids(violation)
      Array(violation[:details]["sample_event_ids"]).map(&:to_i)
    end

    def parse_time(value)
      return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)
      return if value.blank?

      Time.zone.parse(value.to_s)
    rescue ArgumentError
      nil
    end
  end
end
