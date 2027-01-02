module Incidents
  extend Syrus::Host::PluginApi

  GRAPH_READS = %w[list_incident_graphs read_incident_graph list_incident_graph_versions].freeze
  GRAPH_WRITES = %w[create_incident_graph update_incident_graph restore_incident_graph_version archive_incident_graph].freeze
  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "incidents" do
    provides "data_invariants:rule_pack" => "Incidents"
    experimental false
    requires_syrus nil
    display_name "Incidents"
    description "Review shared incidents, filing requests and human decisions across affected repositories."
    long_description "Incidents gives each record a stable INC reference and a readable address. Readers of any affected repository can open the shared record. Disabling the plugin preserves records and their links."
    homepage "https://github.com/tkadauke/syrus"
    author "Thomas Kadauke"
    icon_url "/plugin-icons/incidents.svg"
    category "collaboration"
    default_enabled false
    disableable true
    hosts [ :work_target ]
    optionally_depends_on [ "global_search" ]
    surface filter_subjects: { incident: { model: "Incidents::Incident", chips: {
      "search" => "Incidents::SearchFilter::Text",
      "repository_id" => "Incidents::SearchFilter::RepositoryId",
      "state" => "Incidents::SearchFilter::State",
      "component" => "Incidents::SearchFilter::Component",
      "path" => "Incidents::SearchFilter::Path",
      "responder" => "Incidents::SearchFilter::ResponderKey",
      "work" => "Incidents::SearchFilter::LinkedWork",
      "recurring" => "Incidents::SearchFilter::Recurring",
      "open_follow_up" => "Incidents::SearchFilter::OpenFollowUp",
      "level" => "Incidents::SearchFilter::Level",
      "created_at" => "Filters::Chips::CreatedAt",
      "updated_at" => "Filters::Chips::UpdatedAt"
    } } }
    provides workspace_tabs: "Incidents::WorkspaceTabs", sidebar_pages: "Incidents::SidebarPages", repo_page_tabs: "Incidents::RepoPageTabs",
             "global_search:source" => "Incidents::SearchSource"
    provides ui_slots: "Incidents::UiSlots"
    provides navigation_provider: "Incidents::NavigationProvider"
    provides action_provider: "Incidents::ActionProvider"
    slug_type prefix: "INC", display_label: "Incident", preview_available: true,
              client_path: "/incidents/INC-:id", resolver: "Incidents::SlugType"
    provides ecosystem: "Incidents::Ecosystem", implements: %i[prompt_context review_criteria]
    chat_integration prompt_injectors: "Incidents::PromptSection"
    tick_interval 1.minute
    home_queue :control_plane
    lifecycle domain_subscribers: "Incidents::FollowUpFiling", callback_providers: "Incidents::Callbacks"
    config_schema [
      { key: "l1_minutes", label: "L1 update interval (minutes)", type: :integer, default: 30 },
      { key: "l2_minutes", label: "L2 update interval (minutes)", type: :integer, default: 120 },
      { key: "urgent_review_days", label: "L1 and L2 review (working days)", type: :integer, default: 2 },
      { key: "l3_review_days", label: "L3 review (working days)", type: :integer, default: 7 }
    ]
    route :post, "/api/v1/app/incident_actions/related", to: "api/v1/app/incident_decisions#related"
    route :post, "/api/v1/app/incidents/:id/invitations", to: "api/v1/app/incident_decisions#invitation"
    route :get, "/api/v1/app/incident_preferences", to: "api/v1/app/incident_decisions#preferences"
    route :post, "/api/v1/app/incident_preferences", to: "api/v1/app/incident_decisions#save_preferences"
    private_transcript_tools "search_incidents", "list_incidents", "read_incident", "find_related_incidents", "read_incident_review", "draft_incident_review", "request_incident_review_sign_off", "list_outstanding_incident_work", "propose_incident_follow_up", "set_incident_disposition", "list_incident_links", "link_incident_resource", "unlink_incident_resource", "connect_incident_chat", "preview_incident_chat", *GRAPH_READS, *GRAPH_WRITES, "read_incident_graphs", "publish_incident_graph", "read_incident_timeline", "write_incident_timeline", "list_incident_media", "attach_incident_media", "read_incident_media"
    toolkit chat_tools: "Incidents::ChatToolSet", workflow_tools: "Incidents::WorkflowToolSet", permissions: "Incidents::PermissionProvider"
    route :get, "/api/v1/app/incident_decisions", to: "api/v1/app/incident_decisions#index"
    route :get, "/api/v1/app/incident_decisions/options", to: "api/v1/app/incident_decisions#options"
    route :get, "/api/v1/app/incident_decisions/:id", to: "api/v1/app/incident_decisions#show"
    route :post, "/api/v1/app/incident_decisions/preview", to: "api/v1/app/incident_decisions#preview"
    route :post, "/api/v1/app/incident_decisions/preview_attachment", to: "api/v1/app/incident_decisions#preview_attachment"
    route :post, "/api/v1/app/incident_decisions/attach", to: "api/v1/app/incident_decisions#attach"
    route :post, "/api/v1/app/incident_decisions/file", to: "api/v1/app/incident_decisions#file"
    route :post, "/api/v1/app/incident_decisions", to: "api/v1/app/incident_decisions#create"
    route :post, "/api/v1/app/incident_decisions/:id/decide", to: "api/v1/app/incident_decisions#decide"
    route :get, "/api/v1/app/incident_backlinks", to: "api/v1/app/incident_decisions#backlinks"
    route :get, "/api/v1/app/incidents/:id/review", to: "api/v1/app/incident_decisions#review"
    route :post, "/api/v1/app/incidents/:id/review", to: "api/v1/app/incident_decisions#draft_review"
    route :post, "/api/v1/app/incidents/:id/review/request", to: "api/v1/app/incident_decisions#request_review"
    route :get, "/api/v1/app/incidents/:id/work", to: "api/v1/app/incident_decisions#work"
    route :post, "/api/v1/app/incidents/:id/work", to: "api/v1/app/incident_decisions#link_work"
    route :post, "/api/v1/app/incidents/:id/work/disposition", to: "api/v1/app/incident_decisions#disposition"
    route :post, "/api/v1/app/incidents/:id/work/unlink", to: "api/v1/app/incident_decisions#unlink_work"
    route :get, "/api/v1/app/incident_chats/:group_id", to: "api/v1/app/incident_decisions#linked_incidents"
    route :get, "/api/v1/app/incidents/:id/chat", to: "api/v1/app/incident_decisions#chat"
    route :post, "/api/v1/app/incidents/:id/chat", to: "api/v1/app/incident_decisions#connect_chat"
    route :get, "/api/v1/app/incidents/:id/chat/messages", to: "api/v1/app/incident_decisions#chat_messages"
    route :post, "/api/v1/app/incidents/:id/chat/preview", to: "api/v1/app/incident_decisions#chat_preview"
    route :post, "/api/v1/app/incidents/:id/chat/promote", to: "api/v1/app/incident_decisions#promote"
    route :get, "/api/v1/app/incident_graph_cards/:chat_id", to: "api/v1/app/incident_decisions#graph_card"
    route :get, "/api/v1/app/incidents/:id/graphs", to: "api/v1/app/incident_decisions#graphs"
    route :post, "/api/v1/app/incidents/:id/graphs", to: "api/v1/app/incident_decisions#create_graph"
    route :get, "/api/v1/app/incidents/:id/media", to: "api/v1/app/incident_decisions#media"
    route :post, "/api/v1/app/incidents/:id/media", to: "api/v1/app/incident_decisions#upload"
    route :get, "/api/v1/app/incidents/:id/media/:media_id", to: "api/v1/app/incident_decisions#download"
    route :get, "/api/v1/app/incidents/:id/timeline", to: "api/v1/app/incident_decisions#timeline"
    route :post, "/api/v1/app/incidents/:id/timeline", to: "api/v1/app/incident_decisions#publish"
    route :post, "/api/v1/app/incidents/:id/response", to: "api/v1/app/incident_decisions#respond"
    route :get, "/api/v1/app/incidents/:id/participants", to: "api/v1/app/incident_decisions#participants"
    route :post, "/api/v1/app/incidents/:id/participants", to: "api/v1/app/incident_decisions#participate"
    route :get, "/api/v1/app/incidents", to: "api/v1/app/incidents#index"
    route :get, "/api/v1/app/incidents/:id", to: "api/v1/app/incidents#show"
    route :get, "/api/v1/app/incidents/:id/preview", to: "api/v1/app/incidents#preview"
    route :get, "/api/v1/app/repositories/:repository_id/incidents", to: "api/v1/app/incidents#repository_index"
    frontend workspace_tabs: { "incidents/LinkedIncidents" => "app/frontend/workspaceTabs/LinkedIncidents.tsx" },
             routes: { "incidents/Incidents" => "app/frontend/routes/Incidents.tsx" },
             ui_slots: { "incidents/NotificationOptions" => "app/frontend/ui_slots/NotificationOptions.tsx" },
             repo_tabs: { "incidents/RepositoryIncidents" => "app/frontend/repo_tabs/RepositoryIncidents.tsx" },
             slug_preview_cards: { "INC" => "app/frontend/slugPreviewCards/INC.IncidentPreviewCard.tsx" },
             i18n: [ "app/frontend/i18n/locales/*/incidents.json" ]

    while_enabled do |scope|
      Incidents::SmartFolders.install_into(scope)
    end

    always do |scope|
      scope.effect("incident repositories") do
        Syrus::Host::DataCleanup.register("Repository", "incidents.repository_links") do |repository|
          Incidents::IncidentRepository.retire!(repository)
        end
      end
    end
  end
end
