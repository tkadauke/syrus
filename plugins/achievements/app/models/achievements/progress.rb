module Achievements
  # Plugin-owned, bounded evaluation state. Observation identities make
  # counters replay-safe; callers stop recording after their threshold.
  class Progress < ApplicationRecord
    self.table_name = "achievements_progresses"

    def self.observe!(key:, owner_key:, event_key:, threshold:)
      transaction do
        progress = create_or_find_by!(key:, owner_key:) { |row| row.value = 0 }
        progress.with_lock do
          return progress.value if progress.value >= threshold

          begin
            Observation.create!(key:, owner_key:, event_key: event_key.to_s)
          rescue ActiveRecord::RecordNotUnique
            return progress.value
          end
          progress.update!(value: [ progress.value + 1, threshold ].min)
          progress.value
        end
      end
    end

    # Historical seeding: records the given observations (ignoring any already
    # present) and raises the counter to the number observed, never past the
    # threshold. Deterministic and safe to repeat or interleave with live
    # observation.
    def self.seed!(key:, owner_key:, event_keys:, threshold:)
      keys = event_keys.map(&:to_s).uniq.first(threshold)
      transaction do
        progress = create_or_find_by!(key:, owner_key:) { |row| row.value = 0 }
        progress.with_lock do
          mark_all!(key:, owner_key:, event_keys: keys)
          observed = [ Observation.where(key:, owner_key:).count, threshold ].min
          progress.update!(value: observed) if observed > progress.value
        end
      end
    end

    def self.mark_all!(key:, owner_key:, event_keys:)
      event_keys.map(&:to_s).each_slice(500) do |slice|
        Observation.insert_all(slice.map { |event_key| { key:, owner_key:, event_key: } })
      end
    end

    def self.mark!(key:, owner_key:, event_key:)
      Observation.create_or_find_by!(key:, owner_key:, event_key: event_key.to_s)
    end

    def self.marked?(key:, owner_key:, event_key:)
      Observation.exists?(key:, owner_key:, event_key: event_key.to_s)
    end

    def self.owner_for(key:, event_key:)
      owners = Observation.where(key:, event_key: event_key.to_s).distinct.limit(2).pluck(:owner_key)
      owners.one? ? owners.first : nil
    end

    def self.observed?(key:, event_key:)
      Observation.exists?(key:, event_key: event_key.to_s)
    end
  end
end
