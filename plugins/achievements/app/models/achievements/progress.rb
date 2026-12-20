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
