module AgentInsights
  # Behavior for the `slug_type` manifest declaration in agent_insights.rb,
  # which owns the prefix, label and preview flag.
  class SlugType
    def self.page_size = 20
    def self.slug(id) = "INSIGHT-#{id}"

    def self.visible_to(user)
      return Suggestion.none unless user

      Suggestion.where(repository_id: Syrus::Host::RepositoryRecord.accessible_to(user).select(:id))
    end

    def self.record_for(id, user:)
      visible_to(user).find_by(id:)
    end

    def self.web_path(record)
      "/repositories/#{record.repository_id}/plugin/insights?state=all&page=#{page_for(record)}##{slug(record.id)}"
    end

    def self.api_preview_path(record)
      "/api/v1/app/insight_suggestions/#{record.id}/preview"
    end

    def self.page_for(record)
      pages_for([ record ]).fetch(record.id, 1)
    end

    def self.pages_for(records)
      # Rank the complete state=all lists before filtering to the requested IDs.
      ranked = Suggestion.where(repository_id: records.map(&:repository_id).uniq)
        .select(:id, "ROW_NUMBER() OVER (PARTITION BY repository_id ORDER BY #{Suggestion::DISPLAY_ORDER_SQL}) AS position_in_repo")
      Suggestion.from(ranked, Suggestion.table_name).where(id: records.map(&:id))
        .pluck(:id, :position_in_repo).to_h.transform_values { |position| (position - 1) / page_size + 1 }
    end
  end
end
