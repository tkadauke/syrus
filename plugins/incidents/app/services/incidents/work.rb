module Incidents
  class Work < Participation
    def list(link_id: nil)
      if link_id
        raise Decisions::Invalid unless link_id.is_a?(Integer)

        row = outgoing.find(link_id)
        raise ActiveRecord::RecordNotFound unless targets.resolve(row.target_type, row.target_ref)

        return { incoming: self.class.backlinks(@scope, row.target_type, row.target_ref, excluding: @incident.id) }
      end

      links = outgoing.filter_map do |row|
        target = targets.resolve(row.target_type, row.target_ref)
        next unless target

        recovered = target.delete(:recovered_at)
        target[:recovered_at] = recovered if row.show_recovery?
        self.class.attribution(row).merge(id: row.id, target_type: row.target_type, target_ref: row.target_ref,
          target: target, rationale: SharedText.redact(row.rationale), show_recovery: row.show_recovery?)
      end
      { links: links, incoming: self.class.backlinks(@scope, "incident", @incident.id.to_s),
        responding: responding?, relations: targets.relations }
    end

    def link(target_type:, target_ref:, relationship:, certainty: nil, rationale: nil, show_recovery: false)
      raise Decisions::Invalid unless WorkLink::RELATIONS[target_type]&.include?(relationship) &&
        [ true, false ].include?(show_recovery) && (!show_recovery || target_type == "failure") &&
        (rationale.nil? || (rationale.is_a?(String) && rationale.bytesize <= 4000))
      cause = WorkLink::CAUSES.include?(relationship)
      raise Decisions::Invalid unless cause ? %w[suspected confirmed].include?(certainty) : certainty.nil?

      mutate do
        target = targets.resolve(target_type, target_ref) || raise(ActiveRecord::RecordNotFound)
        if target_type == "incident"
          raise Decisions::Invalid if @incident.id.to_s == target_ref
          raise Decisions::Invalid if relationship == "occurred_during" && (@incident.planned? || target[:level] != "L4")
          raise Decisions::Invalid if relationship == "recurred_from" && (@incident.planned? || target[:level] == "L4")
        end
        attrs = { certainty: certainty, rationale: SharedText.redact(rationale.presence), show_recovery: show_recovery }
        existing = outgoing.for_target(target_type, target_ref).find_by(relationship: relationship)
        if existing
          raise Decisions::Conflict unless existing.slice(*attrs.keys).symbolize_keys == attrs
          next { id: existing.id }
        end
        raise Decisions::Conflict if relationship == "primary" && outgoing.exists?(relationship: "primary")

        row = outgoing.create!(**attrs, author: @actor, target_type: target_type, target_ref: target_ref,
          target_key: Digest::SHA256.hexdigest(target_ref), relationship: relationship)
        @incident.touch
        { id: row.id }
      end
    end

    def unlink(link_id:)
      raise Decisions::Invalid unless link_id.is_a?(Integer)

      mutate do
        row = outgoing.find(link_id)
        raise ActiveRecord::RecordNotFound unless targets.resolve(row.target_type, row.target_ref)

        row.update!(removed_by: @actor, removed_at: Time.current)
        @incident.touch
        { id: row.id }
      end
    end

    def self.backlinks(scope, type, ref, excluding: nil)
      types = type == "job" ? %w[job deploy] : type
      rows = WorkLink.for_target(types, ref).where(incident_id: scope.scope.select(:id)).includes(:incident)
      rows = rows.where.not(incident_id: excluding) if excluding
      rows.map do |row|
        record = row.incident
        attribution(row).merge(title: SharedText.redact(record.title), display_id: record.display_id, path: record.web_path + "?work=1")
      end
    end

    def self.attribution(row)
      { relationship: row.relationship, certainty: row.certainty, author: row.author.slice("actor_kind", "user_id", "coworker_id"),
        created_at: row.created_at.iso8601 }
    end

    private

    def outgoing = WorkLink.active.where(incident: @incident)
    def targets = @targets ||= WorkTargets.new(@user, @scope, delegated: @agent.present?)

    def mutate
      Incident.uncached do
        @incident.with_lock do
          authorize!(@policy)
          yield
        end
      end
    end
  end
end
