class NormalizeResMagnaeObservationKeys < ActiveRecord::Migration[8.1]
  class Observation < ActiveRecord::Base
    self.table_name = "achievements_observations"
  end

  class Progress < ActiveRecord::Base
    self.table_name = "achievements_progresses"
  end

  def up
    return unless table_exists?(:achievements_observations) && table_exists?(:achievements_progresses)

    Observation.where(key: "epics_created").find_each do |observation|
      next unless observation.event_key.match?(/\A\d+\z/)

      canonical = "epic.created:#{observation.event_key}"
      duplicate = Observation.exists?(key: observation.key, owner_key: observation.owner_key, event_key: canonical)
      duplicate ? observation.delete : observation.update_columns(event_key: canonical)
    end

    Progress.where(key: "epics_created").find_each do |progress|
      count = Observation.where(key: progress.key, owner_key: progress.owner_key).count
      progress.update_columns(value: [ count, 100 ].min)
    end
  end

  def down
    # Canonical event identities are valid for both live and historical paths.
  end
end
