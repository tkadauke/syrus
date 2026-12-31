module Coworkers
  class PermissionResetActors
    def self.permission_reset_actors(query:, limit:)
      term = "%#{Coworker.sanitize_sql_like(query.delete_prefix("@"), "!")}%"
      Coworker.where("name LIKE :term ESCAPE '!' OR handle LIKE :term ESCAPE '!'", term:)
        .order(:name, :id).limit(limit).map do |actor|
          { id: actor.to_global_id.to_s, label: "#{actor.name} (@#{actor.handle})" }
        end
    end
  end
end
