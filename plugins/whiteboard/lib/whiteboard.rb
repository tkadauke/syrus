module Whiteboard
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "whiteboard" do
    provides "data_invariants:rule_pack" => "Whiteboard"
    experimental false
    requires_syrus nil
    display_name "Whiteboard"
    description "Excalidraw-based chat whiteboard: workspace sidebar tab plus draw/move/delete/read/" \
      "save/clear/load MCP tools so agents and operators can sketch together on a shared " \
      "per-chat canvas."
    long_description "Whiteboard adds a shared Excalidraw canvas to chat workspaces and exposes drawing tools to chat agents. Operators and agents can sketch flows, annotate ideas, save snapshots, and revisit visual state as part of a planning session.\n\nUse it for design and architecture discussions where text is not enough. The plugin stores whiteboard state per chat and keeps the drawing surface separate from repository code."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/whiteboard.svg"
    author "Thomas Kadauke"
    category "agent_capability"
    default_enabled true
    disableable true
    provides action_provider: "Whiteboard::CanvasActions"
    provides workspace_tabs: "Whiteboard::WorkspaceTabs"
    chat_integration media_sources: "Whiteboard::MediaSource",
                     payload_contributors: "Whiteboard::PayloadContributor",
                     prompt_injectors: "Whiteboard::PromptSection"
    toolkit chat_tools: "Whiteboard::ChatToolSet"
    route :get, "/api/v1/app/chats/:id/whiteboard", to: "api/v1/app/chat_whiteboards#show"
    route :get, "/api/v1/app/chats/:id/whiteboard/files", to: "api/v1/app/chat_whiteboards#files"
    route :patch, "/api/v1/app/chats/:id/whiteboard", to: "api/v1/app/chat_whiteboards#update"
    route :get, "/api/v1/app/chats/:chat_id/whiteboard_snapshots", to: "api/v1/app/whiteboard_snapshots#index"
    route :post, "/api/v1/app/chats/:chat_id/whiteboard_snapshots", to: "api/v1/app/whiteboard_snapshots#create"
    route :get, "/api/v1/app/chats/:chat_id/whiteboard_snapshots/:id", to: "api/v1/app/whiteboard_snapshots#show"
    frontend workspace_tabs: {
          "whiteboard/WhiteboardTab" => "app/frontend/workspaceTabs/WhiteboardTab.tsx"
        },
        i18n: [ "app/frontend/i18n/locales/*/whiteboard.json" ]

    always "chat session compatibility associations" do |_scope|
      unless Syrus::Host::ChatSessionRecord.reflect_on_association(:whiteboard)
        Syrus::Host::ChatSessionRecord.has_one :whiteboard,
                            class_name: "Whiteboard::Board",
                            foreign_key: :chat_session_id,
                            dependent: nil
      end
      unless Syrus::Host::ChatSessionRecord.reflect_on_association(:whiteboard_snapshots)
        Syrus::Host::ChatSessionRecord.has_many :whiteboard_snapshots,
                             class_name: "Whiteboard::Snapshot",
                             foreign_key: :chat_session_id,
                             dependent: nil
      end
      nil
    end

    always do |scope|
      Whiteboard::DataCleanup.install_into(scope)
    end
  end
end
