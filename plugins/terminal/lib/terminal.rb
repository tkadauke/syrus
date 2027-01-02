
module Terminal
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  # Adapters can reserve the shells they manage, including after disablement.
  mattr_accessor :managed_session_ids

  syrus_plugin "terminal" do
    provides "data_invariants:rule_pack" => "Terminal"
    disableable true
    requires_syrus nil
    experimental true
    display_name "Terminal"
    category     "tooling"
    author       "Thomas Kadauke"
    icon_url     "/plugin-icons/terminal.svg"

    # Off by default: a terminal session is a shell on the worker, and the
    # security boundary is the per-session token exchanged over the relay
    # socket, not network isolation.
    default_enabled false
    tick_interval 1.minute

    description "Interactive shell sessions against a running workflow's workspace, streamed to the browser."
    long_description "Terminal opens a real PTY on the worker that owns a workflow's workspace and streams it to the browser over an authenticated Action Cable channel. Sessions survive browser navigation because the PTY lives in the worker-side session until it exits or is killed.\n\nIt is off by default and is a genuine shell: enable it only where operators are trusted with the worker filesystem. Sessions do not survive a worker restart or deploy, and there is no idle timeout."

    link "Open Terminal", "/terminal", description: "Open the top-level Terminal workspace browser."

    lifecycle callback_providers: "Terminal::Callbacks"
    provides action_provider: "Terminal::SessionActions",
             sidebar_pages: "Terminal::SidebarPages",
             navigation_provider: "Terminal::SessionNavigation",
             ui_slots:      "Terminal::UiSlots"

    route :get,    "/api/v1/app/terminal_sessions", to: "api/v1/app/terminal_sessions#index"
    route :post,   "/api/v1/app/terminal_sessions", to: "api/v1/app/terminal_sessions#create"
    route :get,    "/api/v1/app/terminal_sessions/open_count", to: "api/v1/app/terminal_sessions#open_count"
    route :get,    "/api/v1/app/terminal_sessions/workspaces", to: "api/v1/app/terminal_sessions#workspaces"
    route :get,    "/api/v1/app/terminal_sessions/:id", to: "api/v1/app/terminal_sessions#show"
    route :delete, "/api/v1/app/terminal_sessions/:id", to: "api/v1/app/terminal_sessions#destroy"
    route :post,   "/api/v1/app/terminal_sessions/:id/terminate", to: "api/v1/app/terminal_sessions#terminate"
    route :post,   "/api/v1/app/terminal_sessions/:id/remove", to: "api/v1/app/terminal_sessions#remove"
    route :post,   "/api/v1/app/terminal_sessions/:id/rename", to: "api/v1/app/terminal_sessions#rename"
    route :post,   "/api/v1/app/terminal_sessions/:id/kill", to: "api/v1/app/terminal_sessions#kill"

    # Bearer-token, admin-scoped surface — mirrors core's
    # /api/v1/admin/processes for external operator tooling.
    route :get,    "/api/v1/admin/terminal_sessions", to: "api/v1/admin/terminal_sessions#index"
    route :get,    "/api/v1/admin/terminal_sessions/:id", to: "api/v1/admin/terminal_sessions#show"
    route :post,   "/api/v1/admin/terminal_sessions/:id/kill", to: "api/v1/admin/terminal_sessions#kill"

    frontend routes:   { "terminal/Terminal" => "app/frontend/routes/Terminal.tsx" },
             ui_slots: { "terminal/OpenWorkspaceButton" => "app/frontend/ui_slots/OpenWorkspaceButton.tsx" }

    always do |scope|
      Terminal::DataCleanup.install_into(scope)
    end
  end
end
