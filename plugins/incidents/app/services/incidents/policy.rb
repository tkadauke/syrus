module Incidents
  class Policy
    attr_reader :repositories

    def initialize(user, delegated_repository_ids: Syrus::Host::Current.delegated_repository_ids)
      @repositories = Syrus::Host::RepositoryRecord.accessible_to(user)
      @repositories = repositories.where(id: delegated_repository_ids) unless delegated_repository_ids.nil?
    end

    def scope(repository_ids: nil)
      incidents_in(repository_ids ? repositories.where(id: repository_ids) : repositories)
    end

    def for_repository(id)
      selected = repositories.where(id: id)
      raise ActiveRecord::RecordNotFound unless selected.exists?

      incidents_in(selected)
    end

    def find!(reference)
      ref = reference.to_s.downcase
      match = /\Ainc-(\d+)(?:-([a-z0-9]+(?:-[a-z0-9]+)*))?\z/.match(ref)
      relation = scope
      return relation.find(ref) if ref.match?(/\A\d+\z/)
      if match
        relation = relation.where(id: match[1])
        ref = match[2]
      end
      relation = relation.where(id: IncidentSlug.where(slug: ref).select(:incident_id)) if ref
      relation.first || raise(ActiveRecord::RecordNotFound)
    end

    # Never follow a hidden hop, even when the last incident is readable.
    def canonical_for(incident)
      return incident unless incident.merged_into_id

      # Scope both terms. UNION discards repeated edges so a cycle terminates
      # without producing a canonical row.
      edges = scope.select(:id, :merged_into_id)
      first = edges.where(id: incident.id)
      hops = edges.joins("INNER JOIN merge_chain ON merge_chain.merged_into_id = incidents.id")
      Incident.find_by_sql(<<~SQL).first
        WITH RECURSIVE merge_chain AS (
          #{first.to_sql}
          UNION
          #{hops.to_sql}
        )
        SELECT incidents.* FROM incidents
        INNER JOIN merge_chain ON merge_chain.id = incidents.id
        WHERE merge_chain.merged_into_id IS NULL
      SQL
    end

    def repositories_for(incident)
      repositories.where(id: incident.incident_repositories.select(:repository_id))
    end

    private

    def incidents_in(repos)
      links = IncidentRepository.where(repository_id: repos.select(:id))
      Incident.where(id: links.select(:incident_id))
    end
  end
end
