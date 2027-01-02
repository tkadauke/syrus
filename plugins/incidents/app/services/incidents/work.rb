module Incidents
  class Work < Participation
    def list(link_id: nil)
      if link_id
        raise Decisions::Invalid unless link_id.is_a?(Integer)

        row = outgoing.find(link_id)
        raise ActiveRecord::RecordNotFound unless targets.resolve(row.target_type, row.target_ref)

        return { incoming: self.class.backlinks(@scope, row.target_type, row.target_ref, excluding: @incident.id) }
      end

      rows = outgoing.to_a
      resolved = rows.group_by(&:target_type).transform_values do |group|
        targets.resolve_many(group.first.target_type, group.map(&:target_ref))
      end
      links = rows.filter_map do |row|
        target = resolved.fetch(row.target_type)[row.target_ref]&.dup
        next unless target

        recovered = target.delete(:recovered_at)
        target[:recovered_at] = recovered if row.show_recovery?
        self.class.attribution(row).merge(id: row.id, target_type: row.target_type, target_ref: row.target_ref,
          target: target, rationale: SharedText.redact(row.rationale), show_recovery: row.show_recovery?)
      end
      { links: links, incoming: self.class.backlinks(@scope, "incident", @incident.id.to_s),
        responding: responding?, relations: targets.relations, owners: owners,
        follow_ups: self.class.follow_ups(items, links, targets, @scope, today: Time.current.in_time_zone(@user.time_zone).to_date) }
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
        retire_deleted_primary! if relationship == "primary"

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
      backlinks_by_ref(scope, type, [ ref ], excluding: excluding).fetch(ref, [])
    end

    def self.backlinks_by_ref(scope, type, refs, excluding: nil)
      types = type == "job" ? %w[job deploy] : type
      rows = WorkLink.for_target(types, refs).where(incident_id: scope.scope.select(:id)).includes(:incident)
      rows = rows.where.not(incident_id: excluding) if excluding
      rows.group_by(&:target_ref).transform_values { |group| group.map { |row| backlink(row) } }
    end

    def self.backlink(row)
      record = row.incident
      attribution(row).merge(title: SharedText.redact(record.title), display_id: record.display_id, path: record.web_path + "?work=1")
    end

    def self.attribution(row)
      { relationship: row.relationship, certainty: row.certainty, author: row.author.slice("actor_kind", "user_id", "coworker_id"),
        created_at: row.created_at.iso8601 }
    end

    private

    def items = FollowUp.where(incident: @incident)

    def owners
      responders = Responder.where(incident: @incident, user_id: @policy.audience.last)
      Syrus::Host::UserRecord.where(id: responders.select(:user_id)).order(:name, :id).pluck(:id, :name)
    end

    # The daily message and its destination share the same live projection.
    def self.overdue_by_incident(user, scope, today)
      items = FollowUp.where(owner_user_id: user.id, disposition: nil, due_on: ...today)
      incidents = scope.scope.canonical.where(id: items.select(:incident_id)).index_by(&:id)
      by_item = items.where(incident_id: incidents.keys).pluck(:id, :incident_id).to_h
      visible = outstanding_for(user, scope, incidents.values).pluck(:id) & by_item.keys
      visible.group_by { |id| incidents.fetch(by_item.fetch(id)) }
    end

    def self.outstanding_for(user, scope, incident)
      owned = FollowUp.where(incident: incident, owner_user_id: user.id)
      project_follow_ups(user, scope, owned).select { |item| item[:id] && item[:outstanding] }
    end

    def self.project_follow_ups(user, scope, owned)
      targets = WorkTargets.new(user, scope)
      rows = WorkLink.active.where(incident_id: owned.select(:incident_id), target_type: "job", relationship: "prevents", id: owned.select(:work_link_id))
      jobs = targets.resolve_many("job", rows.map(&:target_ref))
      links = rows.filter_map do |row|
        target = jobs[row.target_ref]
        next unless target

        attribution(row).merge(id: row.id, target: target, target_type: "job", target_ref: row.target_ref)
      end
      follow_ups(owned, links, targets, scope, today: Time.current.in_time_zone(user.time_zone).to_date)
    end

    def self.follow_ups(items, links, targets, scope, today:)
      assigned, standalone = items.order(:id).partition(&:work_link_id)
      by_link = assigned.index_by(&:work_link_id)
      linked = links.filter_map do |link|
        next unless link[:target_type] == "job" && link[:relationship] == "prevents"

        item = by_link[link[:id]] || FollowUp.new(work_link_id: link[:id])
        item.project(FollowUp.outcome(link[:target]), today: today).merge(job_id: link[:target_ref].to_i)
      end
      proposals = Syrus::Host::ChatProposalRecord.where(id: standalone.filter_map(&:chat_proposal_id),
        repository_id: scope.repositories.select(:id)).index_by(&:id)
      filed = targets.resolve_many("job", proposals.values.filter_map(&:job_id).map(&:to_s))
      linked + standalone.filter_map do |item|
        next item.project(nil, today: today) unless item.chat_proposal_id

        proposal = proposals[item.chat_proposal_id]
        next unless proposal && proposal.repository_id == item.repository_id
        if proposal.job_id
          target = filed[proposal.job_id.to_s]
          next unless proposal.state == "confirmed" && proposal.filed_at && target && target[:repository_id] == item.repository_id

          next item.project(FollowUp.outcome(target), today: today).merge(job_id: proposal.job_id, needs_attachment: true)
        end

        status = %w[withdrawn rejected].include?(proposal.state) ? "decision_needed" : "proposal_pending"
        item.project(status, today: today)
      end
    end

    def outgoing = WorkLink.active.where(incident: @incident)
    def targets = @targets ||= WorkTargets.new(@user, @scope, delegated: @agent.present?)

    # Absence from the viewer's scope is insufficient. Only retire a deleted
    # Job, under the incident lock and in the replacement's transaction.
    def retire_deleted_primary!
      primary = outgoing.find_by(relationship: "primary")
      return unless primary

      raise Decisions::Conflict if Syrus::Host::JobRecord.exists?(id: primary.target_ref)

      primary.update!(removed_by: @actor, removed_at: Time.current)
    end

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
