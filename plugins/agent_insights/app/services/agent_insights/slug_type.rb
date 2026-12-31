module AgentInsights
  # Behavior for the slug_type declaration in agent_insights.rb.
  class SlugType
    def self.page_size = 20

    def self.record_for(id, user:) = records_for([ id ], user:)[id]

    def self.records_for(ids, user:)
      return {} unless user

      visible = Syrus::Host::RepositoryRecord.accessible_to(user).select(:id)
      requested = Suggestion.where(id: ids, repository_id: visible)
      # Rank within each authorized repository before filtering to the saved
      # IDs. Only the requested records and their positions leave the database.
      positions = ranked(requested.select(:repository_id))
      requested.joins("INNER JOIN (#{positions.to_sql}) positions ON positions.id = agent_insight_suggestions.id")
        .select("agent_insight_suggestions.*, positions.display_position").index_by(&:id)
    end

    def self.ranked(repository_ids)
      Suggestion.where(repository_id: repository_ids)
        .select(:id, "ROW_NUMBER() OVER (PARTITION BY repository_id ORDER BY #{Suggestion::DISPLAY_ORDER_SQL}) AS display_position")
    end
    private_class_method :ranked

    def self.web_path(record)
      "/repositories/#{record.repository_id}/plugin/insights?state=all&page=#{page_for(record)}#INSIGHT-#{record.id}"
    end

    def self.api_preview_path(record)
      "/api/v1/app/insight_suggestions/#{record.id}/preview"
    end

    def self.page_for(record)
      position = if record.has_attribute?(:display_position)
        record.display_position
      else
        Suggestion.from(ranked(record.repository_id), :positions).where("positions.id = ?", record.id).pick("positions.display_position")
      end
      return 1 unless position

      (position - 1) / page_size + 1
    end
  end
end
