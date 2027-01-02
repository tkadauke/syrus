require "design_docs/data_cleanup"

module DesignDocs
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "design_docs" do
    provides "data_invariants:rule_pack" => "DesignDocs"
    experimental false
    requires_syrus nil
    display_name "Design Docs"
    description "First-party collaborative Markdown design documents with repository links, versions, comments, and suggestions."
    long_description "Design Docs adds database-backed collaborative Markdown documents to Syrus. Documents have canonical DOC identifiers, auditable versions, repository associations, explicit collaborators for private drafts, inline discussion anchors, and owner-reviewed suggestions.\n\nThis is first-party authoring data, separate from attachment-oriented repository and job Documents."
    homepage "https://github.com/tkadauke/syrus"
    author "Thomas Kadauke"
    icon_url "/plugin-icons/design_docs.svg"
    category "collaboration"
    default_enabled false
    disableable true
    optionally_depends_on [ "global_search" ]
    events "design_doc.upserted" => :async,
           "design_doc.deleted" => :async
    lifecycle callback_providers: "DesignDocs::Callbacks",
              domain_subscribers: "DesignDocs::Subscribers"
    provides action_provider: "DesignDocs::DocumentActions"
    provides sidebar_pages: "DesignDocs::SidebarPages",
             "incidents:work_target" => "DesignDocs::WorkTarget",
             repo_page_tabs: "DesignDocs::RepoPageTabs",
             workspace_tabs: "DesignDocs::WorkspaceTabs",
             "global_search:source" => "DesignDocs::SearchSource"
    slug_type prefix: "DOC", display_label: "Design Doc", preview_available: true,
              client_path: "/design_docs/:id", resolver: "DesignDocs::SlugType"
    toolkit workflow_tools: "DesignDocs::WorkflowToolSet", chat_tools: "DesignDocs::ChatToolSet", permissions: "DesignDocs::PermissionProvider"
    surface filter_subjects: { design_doc: { model: "DesignDocs::DesignDoc", chips: "DesignDocs::SmartFolders::CHIPS" } }
    cli_commands [
      {
        path: %w[docs list], summary: "List design docs", handler: "DesignDocs::Cli::List",
        flags: [ { name: "repo", type: :string } ]
      },
      {
        path: %w[docs show], summary: "Show a design doc", handler: "DesignDocs::Cli::Show",
        arguments: [ { name: "DOC-ID", type: :string, required: true } ]
      }
    ]
    route :get, "/api/v1/app/design_docs", to: "api/v1/app/design_docs#index"
    route :patch, "/api/v1/app/design_docs/preferences", to: "api/v1/app/design_docs#preferences"
    route :post, "/api/v1/app/design_docs", to: "api/v1/app/design_docs#create"
    route :get, "/api/v1/app/design_docs/:id", to: "api/v1/app/design_docs#show"
    route :get, "/api/v1/app/design_docs/:id/preview", to: "api/v1/app/design_docs#preview"
    route :patch, "/api/v1/app/design_docs/:id", to: "api/v1/app/design_docs#update"
    route :put, "/api/v1/app/design_docs/:id", to: "api/v1/app/design_docs#update"
    route :get, "/api/v1/app/design_docs/:id/versions", to: "api/v1/app/design_docs#versions"
    route :get, "/api/v1/app/design_docs/:id/versions/:version_id/threads", to: "api/v1/app/design_docs#version_threads"
    route :post, "/api/v1/app/design_docs/:id/comments", to: "api/v1/app/design_docs#comments"
    route :post, "/api/v1/app/design_docs/:id/suggestions", to: "api/v1/app/design_docs#create_suggestion"
    route :post, "/api/v1/app/design_docs/:id/threads/:thread_id/resolve", to: "api/v1/app/design_docs#resolve_thread"
    route :post, "/api/v1/app/design_docs/:id/suggestions/:suggestion_id/accept", to: "api/v1/app/design_docs#accept_suggestion"
    route :post, "/api/v1/app/design_docs/:id/suggestions/:suggestion_id/reject", to: "api/v1/app/design_docs#reject_suggestion"
    route :get, "/api/v1/app/repositories/:repository_id/design_docs", to: "api/v1/app/design_docs#repository_index"
    route :get, "/api/v1/admin/design_docs", to: "api/v1/admin/design_docs#index"
    route :post, "/api/v1/admin/design_docs", to: "api/v1/admin/design_docs#create"
    route :get, "/api/v1/admin/design_docs/:id", to: "api/v1/admin/design_docs#show"
    route :patch, "/api/v1/admin/design_docs/:id", to: "api/v1/admin/design_docs#update"
    route :get, "/api/v1/admin/design_docs/:id/versions", to: "api/v1/admin/design_docs#versions"
    frontend routes: {
          "design_docs/DesignDocs" => "app/frontend/routes/DesignDocs.tsx"
        },
        repo_tabs: {
          "design_docs/RepositoryDesignDocs" => "app/frontend/repo_tabs/RepositoryDesignDocs.tsx"
        },
        workspace_tabs: {
          "design_docs/WorkspaceDesignDocs" => "app/frontend/workspaceTabs/WorkspaceDesignDocs.tsx"
        },
        slug_preview_cards: {
          "DOC" => "app/frontend/slugPreviewCards/DOC.DesignDocPreviewCard.tsx"
        },
        i18n: [ "app/frontend/i18n/locales/*/design_docs.json" ]

    # Rows this plugin owns on core records outlive it being disabled, and
    # still have to go when their owner does.
    always do |scope|
      DesignDocs::DataCleanup.install_into(scope)
    end

    while_enabled do |scope|
      DesignDocs::SmartFolders.install_into(scope)
    end
  end
end
