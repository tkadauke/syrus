module Incidents
  class Preference < Syrus::Host::Record
    self.table_name = "incident_preferences"

    def self.for(user)
      find_or_initialize_by(user_id: user.id) do |row|
        row.assign_attributes(repository_ids: [], levels: [], channels: [])
      end
    end

    def save_choices!(params, repositories)
      ids, selected, destinations = params.values_at(:repository_ids, :levels, :channels)
      raise Decisions::Invalid unless [ ids, selected, destinations ].all? { |list| list.is_a?(Array) } &&
        ids.all? { |id| id.is_a?(Integer) } && (ids - repositories.pluck(:id)).empty? &&
        (selected - %w[L1 L2 L3 L4]).empty? &&
        destinations.all? { |key| key.is_a?(String) && key.match?(/\A[a-z][a-z0-9_-]{0,63}\z/) }

      update!(repository_ids: ids.uniq, levels: selected.uniq, channels: destinations.uniq)
    end

    def matches?(incident, visible_ids)
      (levels.any? || repository_ids.any?) && (levels.empty? || levels.include?(incident.level)) &&
        (repository_ids.empty? || repository_ids.intersect?(visible_ids))
    end
  end
end
