module Incidents
  # Compute viewer-dependent fields from live targets, never the shared index.
  class SearchFacts
    attr_reader :viewer, :policy

    def initialize(viewer, policy = Policy.new(viewer), delegated: false)
      @viewer = viewer
      @today = Time.current.in_time_zone(viewer.time_zone).to_date
      @policy = policy
      @targets = WorkTargets.new(viewer, policy, delegated: delegated)
    end

    # Several folders ask for different states of the same visible list.
    # Share one projection per request and keep only the latest scope.
    def ids_in_state(scope, state)
      unless @state_scope == scope.to_sql
        groups = Hash.new { |hash, key| hash[key] = [] }
        scope.select(:id, :level).find_in_batches(batch_size: 200) do |records|
          Incident.decision_states(records).each { |id, key| groups[key] << id }
        end
        @state_scope = scope.to_sql
        @state_ids = groups
      end
      @state_ids[state]
    end

    def self.states(records)
      latest = DecisionEvent.latest_transitions(records.map(&:id))
      records.to_h { |record| [ record.id, record.state_after(latest[record.id]&.decision_request) ] }
    end

    def self.lessons(ids)
      DecisionRequest.where(incident_id: ids, action: "sign_off").joins(:decision)
        .where(incident_decision_events: { outcome: "accepted" }).order(id: :desc)
        .pluck(:incident_id, :proposal).group_by(&:first).transform_values do |rows|
          rows.map { |_, proposal| SharedText.fields(proposal.slice(*DecisionPolicy::Review::PREVENTION, "lesson")) }
        end
    end

    def links(ids, types)
      result = Hash.new { |hash, id| hash[id] = [] }
      WorkLink.active.where(incident_id: ids, target_type: types).group_by(&:target_type).each do |type, rows|
        visible = @targets.resolve_many(type, rows.map(&:target_ref))
        rows.each { |row| result[row.incident_id] << row if visible.key?(row.target_ref) }
      end
      result
    end

    def repository_slugs(ids)
      areas = Hash.new { |hash, id| hash[id] = [] }
      memberships = IncidentRepository.where(incident_id: ids, repository_id: @policy.repositories.select(:id))
      slugs = @policy.repositories.where(id: memberships.select(:repository_id)).to_h { |repo| [ repo.id, repo.slug ] }
      memberships.pluck(:incident_id, :repository_id).each { |id, repo| areas[id] << slugs.fetch(repo) }
      areas
    end

    def targets_for(ids)
      areas = repository_slugs(ids)
      [ areas, recurring_ids(ids), follow_ups(ids, areas) ]
    end

    def recurring_ids(ids)
      recurrence_links = WorkLink.active.where(incident_id: ids, relationship: "recurred_from", target_type: "incident")
        .pluck(:incident_id, :target_ref)
      canonical = @policy.canonical_ids_for(recurrence_links.map(&:last).uniq)
      recurrence_links.filter_map do |source, ref|
        destination = canonical[ref.to_i]
        source if destination && destination != source
      end.to_set
    end

    def follow_ups(ids, areas = nil)
      jobs = []
      by_link = {}
      links = WorkLink.active.where(incident_id: ids, relationship: %w[affected prevents],
        target_type: %w[repository component path job])
      links = links.where(target_type: "job") unless areas
      links.group_by(&:target_type).each do |type, rows|
        targets = @targets.resolve_many(type, rows.map(&:target_ref))
        rows.each do |row|
          target = targets[row.target_ref] || next
          areas[row.incident_id] << target[:title] if areas && row.relationship == "affected"
          next unless type == "job" && row.relationship == "prevents"

          by_link[row.id] = row.incident_id
          jobs << { id: row.id, relationship: row.relationship, target_type: type, target_ref: row.target_ref, target: target }
        end
      end
      items = FollowUp.where(incident_id: ids)
      standalone = items.where(work_link_id: nil).pluck(:id, :incident_id).to_h
      projected = Work.follow_ups(items, jobs, @targets, @policy, today: @today)
      projected.group_by { |item| item[:link_id] ? by_link[item[:link_id]] : standalone[item[:id]] }
    end
  end
end
