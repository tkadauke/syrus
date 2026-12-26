module Achievements
  module Historical
    # Silent historical recognition. Reconstructs every founding Honor that
    # retained records can prove and writes it as a normal, collection-visible
    # unlock marked `historical`, so it never becomes a pending reveal.
    #
    # Safe to run any number of times and from several workers: every write is
    # the idempotent Unlock.record!/Progress.seed!, a lease on the per-version
    # marker keeps workers from duplicating effort, and completed definitions
    # are checkpointed so an interrupted pass resumes where it stopped.
    class Reconciler
      Outcome = Data.define(:status, :created)

      def self.call(version: Catalog::RECONCILIATION_VERSION, registry: Achievements::Registry.default, now: Time.current)
        new(version:, registry:, now:).call
      end

      def initialize(version:, registry:, now:)
        @version = version
        @registry = registry
        @now = now
      end

      def call
        return Outcome.new(status: :disabled, created: []) unless Achievements.enabled?

        marker = Reconciliation.for_version(@version)
        return Outcome.new(status: :completed, created: []) if marker.completed?
        return Outcome.new(status: :leased, created: []) unless marker.claim!(now: @now)

        created = []
        context = Context.new(now: @now)
        @registry.definitions.each do |definition|
          next if marker.completed_key_list.include?(definition.key)

          unless Achievements.enabled?
            marker.release!(now: @now)
            return Outcome.new(status: :interrupted, created:)
          end

          reconstructor = Reconstructors.for(definition.key)
          result = reconstructor ? reconstructor.call(context) : nil
          skips = (result&.skips || []).map(&:to_h)
          skips << Skip.new(definition_key: definition.key, reason: "no_reconstructor", detail: {}).to_h unless reconstructor
          created.concat(apply(definition, result)) if result
          log_skips(skips)
          return lost_lease(marker, created) unless marker.record_progress!(definition.key, skips, now: @now)
          return lost_lease(marker, created) unless marker.renew!(now: @now)
        end
        return lost_lease(marker, created) unless marker.complete!(now: @now)
        Outcome.new(status: :completed, created:)
      rescue StandardError
        marker&.release!(now: @now) unless marker&.completed?
        raise
      end

      private

      def lost_lease(marker, created)
        status = marker.reload.completed? ? :completed : :leased
        Outcome.new(status:, created:)
      end

      def apply(definition, result)
        result.claims.filter_map do |claim|
          unlock, created = Unlock.record!(
            claim.definition_key, user_id: claim.user_id, subject: claim.subject, evidence: claim.evidence,
            registry: @registry, at: [ claim.qualified_at || @now, @now ].min,
            award_source: Unlock::HISTORICAL, materialized_at: @now
          )
          created ? unlock : nil
        end.tap do
          result.seeds.each { |seed| Progress.seed!(key: seed.key, owner_key: seed.owner_key, event_keys: seed.event_keys, threshold: seed.threshold) }
          result.marks.group_by { |key, owner, _| [ key, owner ] }.each do |(key, owner), rows|
            Progress.mark_all!(key:, owner_key: owner, event_keys: rows.map(&:last))
          end
        end
      end

      def log_skips(skips)
        skips.each { |entry| Rails.logger.info("[achievements] reconciliation_skip #{entry.to_json}") }
      end
    end
  end
end
