module Invariants
  # A state the Lean models prove unreachable must not occur.
  #
  # Reconciler issue kinds whose entry in formal/coverage/items/ says
  # `"expected": "never"` keep their repair, but seeing one means an
  # assumption a proof made is wrong or a model has drifted from the code
  # somewhere the mirror and conformance checks cannot see
  # (formal/INTEGRATION.md, layer 4). Formal::ProvedUnreachableAlarm reads the
  # reconciler's recorded activity; this runs it on the monitor's schedule so
  # a sighting opens an episode instead of waiting for someone to run
  # `bin/rails formal:alarms`.
  class ProvedUnreachable < Base
    DEFAULTS = { window: 24.hours }.freeze

    def self.sighting_window = DEFAULTS.fetch(:window)

    def violations
      result = Formal::ProvedUnreachableAlarm.call(since: now - options.fetch(:window), upto: now, scope: scope)
      result.sightings.map do |sighting|
        violation(
          severity: :critical,
          subject_type: "FormalCoverageItem",
          subject_id: sighting.item_id,
          discriminator: sighting.issue_kind,
          since: sighting.last_seen_at,
          message_params: { issue_kind: sighting.issue_kind, item: sighting.item_id, count: sighting.count,
                            hours: (options.fetch(:window) / 1.hour).round },
          details: {
            item_id: sighting.item_id,
            issue_kind: sighting.issue_kind,
            count: sighting.count,
            last_seen_at: iso(sighting.last_seen_at),
            sample_event_ids: sighting.sample_event_ids
          }
        )
      end
    end
  end
end
