module AgentActivity
  extend Syrus::Host::PluginApi

  FILTER_CHIPS = {
    "repository_id"  => "Filters::Chips::AgentActivity::RepositoryId",
    "job_id"         => "Filters::Chips::AgentActivity::JobId",
    "step_kind"      => "Filters::Chips::AgentActivity::StepKind",
    "agent_provider" => "Filters::Chips::AgentActivity::AgentProvider",
    "status"         => "Filters::Chips::AgentActivity::Status",
    "window"         => "Filters::Chips::AgentActivity::Window"
  }.freeze

  syrus_plugin "agent_activity" do
    default_enabled true

    disableable true
    experimental false
    requires_syrus nil
    display_name "Agent Activity"
    description "Live feed of agent sessions -- one card per agentic Run, headlined by what it actually decided."
    long_description "Agent Activity surfaces workflow, chat, and design-doc agents as session cards: role and label come structurally from each Agent's resumable, never from scanning transcript text, and each card's headline is the one-line outcome the session itself submitted. An operator-scoped page shows sessions across the repositories they can see; an admin-wide page shows every workflow/design-doc session on the instance while chat sessions stay self-scoped. Both are live, sessions-only feeds -- no checks, no triggers -- workflow cards open an inline transcript drawer, while chat cards link to the live chat."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/agent_activity.svg"
    author "Thomas Kadauke"
    category "observability"

    provides navigation_provider: "AgentActivity::SessionNavigation",
             sidebar_pages: "AgentActivity::SidebarPages",
             admin_pages: "AgentActivity::AdminPages"
    surface filter_subjects: { agent_activity: { model: "Agent", chips: FILTER_CHIPS } }

    route :get, "/api/v1/app/agent_activity/sessions", to: "api/v1/app/agent_activity#sessions"
    route :get, "/api/v1/app/admin/agent_activity/sessions", to: "api/v1/app/admin/agent_activity#sessions"
    route :get, "/api/v1/app/admin/agent_activity/sessions/:run_id/artifacts", to: "api/v1/app/admin/agent_activity#artifacts"
    route :get, "/api/v1/app/agent_activity/sessions/:id", to: "api/v1/app/agent_activity#show"
    route :get, "/api/v1/app/admin/agent_activity/sessions/:id", to: "api/v1/app/admin/agent_activity#show"
    route :get, "/agent_activity/sessions/:id", to: "spa#show"
    route :get, "/admin/agent_activity/sessions/:id", to: "spa#show"
    route :get, "/admin/agent_activity", to: "spa#show"

    frontend routes: {
          "agent_activity/AgentActivity" => "app/frontend/routes/AgentActivity.tsx",
          "agent_activity/AdminAgentActivity" => "app/frontend/routes/AdminAgentActivity.tsx"
        },
        i18n: [ "app/frontend/i18n/locales/*/agent_activity.json" ]

    while_enabled do |scope|
      AgentActivity::SmartFolders.install_into(scope)
    end
  end
end
