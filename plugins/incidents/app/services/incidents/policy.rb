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

      Incident.find_by_sql(<<~SQL).first
        #{merge_chain_sql([ incident.id ])}
        SELECT incidents.* FROM incidents
        INNER JOIN merge_chain ON merge_chain.id = incidents.id
        WHERE merge_chain.merged_into_id IS NULL
      SQL
    end

    def canonical_ids_for(ids)
      return {} if ids.empty?

      Incident.connection.select_rows(<<~SQL).to_h
        #{merge_chain_sql(ids)}
        SELECT source_id, id FROM merge_chain WHERE merged_into_id IS NULL
      SQL
    end

    def repositories_for(incident)
      repositories.where(id: incident.incident_repositories.select(:repository_id))
    end

    private

    # Both terms enforce visibility. UNION stops cycles independently for
    # each starting incident, including when several paths converge.
    def merge_chain_sql(ids)
      edges = scope.select(:id, :merged_into_id)
      first = edges.where(id: ids).select("incidents.id AS source_id")
      hops = edges.joins("INNER JOIN merge_chain ON merge_chain.merged_into_id = incidents.id")
        .select("merge_chain.source_id")
      <<~SQL
        WITH RECURSIVE merge_chain AS (
          #{first.to_sql}
          UNION
          #{hops.to_sql}
        )
      SQL
    end

    def incidents_in(repos)
      links = IncidentRepository.where(repository_id: repos.select(:id))
      Incident.where(id: links.select(:incident_id))
    end
  end
end
