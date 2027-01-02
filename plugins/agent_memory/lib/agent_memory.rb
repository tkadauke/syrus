require "agent_memory/data_cleanup"

module AgentMemory
  extend Syrus::Host::PluginApi

  FILTER_CHIPS = {
    "content"       => "Filters::Chips::AgentMemory::Content",
    "scope"         => "Filters::Chips::AgentMemory::Scope",
    "kind"          => "Filters::Chips::AgentMemory::Kind",
    "repository_id" => "Filters::Chips::AgentMemory::RepositoryId",
    "published"     => "Filters::Chips::AgentMemory::Published",
    "created_at"    => "Filters::Chips::CreatedAt",
    "updated_at"    => "Filters::Chips::UpdatedAt"
  }.freeze

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "agent_memory" do
    provides action_provider: "AgentMemory::ActionProvider"
    provides "data_invariants:rule_pack" => "AgentMemory"
    experimental false
    requires_syrus nil
    display_name "Agent Memory"
    description "Durable facts agents remember between runs, scoped per user and repository."
    long_description "Agent Memory is the store behind `write_memory` and its siblings: short, durable facts an agent records in one run and reads back in the next -- a user's preferences, a project decision, a correction worth not repeating.\n\nIt registers as Syrus's `memory_store`, which means it is swappable rather than merely optional: disable it and prompts simply carry no memory section, or replace it with a different store entirely."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/agent_memory.svg"
    author "Thomas Kadauke"
    category "agent_capability"
    default_enabled true
    disableable true
    provides memory_store: "AgentMemory::Store", key: :agent_memory,
      provisional: %i[prompt_context chat_context_lines chat_instructions selected_review_memories backup_export backup_import selective_deletion user_purge]
    provides sidebar_pages: "AgentMemory::SidebarPages"
    toolkit workflow_tools: "AgentMemory::McpToolSet", chat_tools: "AgentMemory::ChatToolSet", permissions: "AgentMemory::PermissionProvider"
    surface filter_subjects: { memory: { model: "AgentMemory::Entry", chips: FILTER_CHIPS } }
    route :get, "/api/v1/app/memories", to: "api/v1/app/memories#index"
    route :post, "/api/v1/app/memories", to: "api/v1/app/memories#create"
    route :patch, "/api/v1/app/memories/:id", to: "api/v1/app/memories#update"
    route :delete, "/api/v1/app/memories/:id", to: "api/v1/app/memories#destroy"
    route :post, "/api/v1/app/memories/:id/publish", to: "api/v1/app/memories#publish"
    route :delete, "/api/v1/app/memories/:id/publish", to: "api/v1/app/memories#unpublish"
    route :get, "/api/v1/app/memories/metadata", to: "api/v1/app/memories#metadata"
    route :get, "/api/v1/app/memories/backup", to: "api/v1/app/memory_backups#show"
    route :post, "/api/v1/app/memories/backup/preview", to: "api/v1/app/memory_backups#preview"
    route :post, "/api/v1/app/memories/backup/import", to: "api/v1/app/memory_backups#create"
    route :get, "/api/v1/app/memories/:id/audit_events", to: "api/v1/app/memories#audit_events"
    frontend routes: { "agent_memory/Memories" => "app/frontend/routes/Memories.tsx" },
        i18n: [ "app/frontend/i18n/locales/*/agent_memory.json" ]

    # Rows this plugin owns on core records outlive it being disabled, and
    # still have to go when their owner does.
    always do |scope|
      AgentMemory::DataCleanup.install_into(scope)
    end
  end
end
