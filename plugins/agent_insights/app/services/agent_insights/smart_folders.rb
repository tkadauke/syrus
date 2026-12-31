module AgentInsights
  module SmartFolders
    SUBJECT = "agent_insight"

    BUILTINS = [
      { key: "agent_insights_pending", name: "Pending", visibility: :always, filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "pending" } ] } },
      { key: "agent_insights_accepted", name: "Accepted", visibility: :always, filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "accepted" } ] } },
      { key: "agent_insights_dismissed", name: "Dismissed", visibility: :always, filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "dismissed" } ] } },
      { key: "agent_insights_retired", name: "Retired", visibility: :always, filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "retired" } ] } },
      { key: "agent_insights_all", name: "All", visibility: :always, filter: { "and" => [] } }
    ].freeze

    CHIPS = {
      "state" => "Filters::Chips::AgentInsights::State",
      "severity" => "Filters::Chips::AgentInsights::Severity",
      "proposal_type" => "Filters::Chips::AgentInsights::ProposalType",
      "category" => "Filters::Chips::AgentInsights::Category",
      "confidence" => "Filters::Chips::AgentInsights::Confidence",
      "created_job_present" => "Filters::Chips::AgentInsights::CreatedJobPresent",
      "has_memory_suggestion" => "Filters::Chips::AgentInsights::HasMemorySuggestion",
      "repository_id" => "Filters::Chips::RepositoryId",
      "user_id" => "Filters::Chips::AgentInsights::UserId",
      "job_id" => "Filters::Chips::AgentInsights::JobId",
      "created_job_id" => "Filters::Chips::AgentInsights::CreatedJobId",
      "target_memory_id" => "Filters::Chips::AgentInsights::TargetMemoryId",
      "target_insight_id" => "Filters::Chips::AgentInsights::TargetInsightId",
      "superseded_by_insight_id" => "Filters::Chips::AgentInsights::SupersededByInsightId",
      "superseded_by_job_id" => "Filters::Chips::AgentInsights::SupersededByJobId",
      "created_at" => "Filters::Chips::CreatedAt",
      "accepted_at" => "Filters::Chips::AgentInsights::AcceptedAt",
      "dismissed_at" => "Filters::Chips::AgentInsights::DismissedAt",
      "retired_at" => "Filters::Chips::AgentInsights::RetiredAt"
    }.freeze

    module_function

    def install_into(scope)
      scope.effect("agent_insights smart folders") do
        Syrus::Host::SmartFolder.register_subject!(
          SUBJECT,
          builtins: BUILTINS,
          label: "Agent Insights",
          effective_filter_contract: :smart_folder_resolution,
          path: ->(**query) { path(**query) },
          navigation_path: ->(**query) { navigation_path(**query) }
        )
      end
    end

    def path(**query)
      params = query.compact_blank
      params.empty? ? "/agent_insights" : "/agent_insights?#{params.to_query}"
    end

    # Canonical pages: the admin list, or the repository's Insights tab when
    # a repository is named. `path` keeps the legacy payload prefix that the
    # API consumers rewrite.
    def navigation_path(repository_id: nil, **query)
      params = query.compact_blank
      base = repository_id ? "/repositories/#{repository_id}/plugin/insights" : "/admin/insights"
      params.empty? ? base : "#{base}?#{params.to_query}"
    end

    def default_folder
      Syrus::Host::SmartFolder.ensure_builtins_for_subject!(SUBJECT)
      Syrus::Host::SmartFolder.builtins(SUBJECT).find_by(name: "Pending")
    end
  end
end
