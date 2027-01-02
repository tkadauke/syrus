Rails.application.routes.draw do
  # Relay daemons (machine credentials) get their own cable server; it must be
  # mounted before the user-facing /cable prefix.
  mount RuntimeRelay::CableServer => "/cable/runtime_relay"
  mount ActionCable.server => "/cable"
  # External MCP clients authenticated by an McpBridgeToken.
  match McpBridge::Endpoint::PATH, to: McpBridge::Endpoint, via: %i[ get post delete ]

  get "session/new", to: "spa#show", as: :new_session
  resource :session, only: %i[ create destroy ]
  get "auth/:provider", to: "sign_in_providers#start", as: :sign_in_provider
  get "auth/:provider/callback", to: "sign_in_providers#callback", as: :sign_in_provider_callback
  get "passwords/new", to: "spa#show", as: :new_password
  post "passwords", to: "passwords#create", as: :passwords
  post "webhooks/github", to: "webhooks/github#create"
  get "passwords/:token/edit", to: "spa#show", as: :edit_password
  match "passwords/:token", to: "passwords#update", as: :password, via: %i[ patch put ]
  get "users/new", to: "spa#show", as: :new_user
  resources :users, only: %i[ create ]

  get "credentials", to: "spa#show", as: :credentials_settings
  get "credentials/edit", to: "spa#show", as: :edit_credentials
  get "setup", to: "spa#show", as: :setup
  get "*workspace_root/.syrus/chat-workspaces/:id/repositories/:owner/:repo/*path",
    to: "api/v1/app/chats#workspace_file_raw",
    constraints: { id: /\d+/ },
    format: false,
    as: :chat_workspace_file_raw

  # Admin REST API. Prefix ownership is documented in
  # docs/engineering/architecture/admin_api_prefixes.md.
  namespace :api do
    namespace :v1 do
      namespace :app do
        get "bootstrap", to: "bootstrap#show"
        get "plugin_frontends/:plugin_name/:kind", to: "plugin_frontends#show",
          constraints: { plugin_name: /[a-zA-Z0-9_-]+/, kind: /bundle|css/ }
        get "plugin_frontends/:plugin_name/locales/:locale/:namespace", to: "plugin_frontends#locale",
          constraints: { plugin_name: /[a-zA-Z0-9_-]+/, locale: /en|de|la/, namespace: /[a-zA-Z0-9_-]+/ }
        get "me", to: "me#show"
        get "setup", to: "setup#show"
        patch "theme", to: "theme#update"
        get "themes", to: "themes#index"
        post "themes", to: "themes#create"
        patch "themes/reorder", to: "themes#reorder"
        get "themes/:id", to: "themes#show", constraints: { id: /\d+/ }
        patch "themes/:id", to: "themes#update", constraints: { id: /\d+/ }
        delete "themes/:id", to: "themes#destroy", constraints: { id: /\d+/ }
        get "auth/status", to: "auth#status"
        resource :account_security, controller: "account_security", only: %i[show update] do
          post :confirm_password
          get :passkey_options
          post :confirm_passkey
        end
        get "auth/signup", to: "auth#signup"
        post "auth/session", to: "auth#create_session"
        delete "auth/session", to: "auth#destroy_session"
        post "auth/users", to: "auth#create_user"
        post "auth/passwords", to: "auth#create_password"
        get "auth/passwords/:token", to: "auth#validate_password"
        patch "auth/passwords/:token", to: "auth#update_password"
        resource :passkeys, only: [] do
          get :registration_options
          post :register
          get :authentication_options
          post :authenticate
        end
        resources :passkeys, only: %i[index destroy]
        post "bug_reports", to: "bug_reports#create"
        post "bug_reports/chat", to: "bug_reports#chat"
        post "browser_errors", to: "browser_errors#create"
        post "event_actions/file_job", to: "event_actions#file_job"
        post "performance_events", to: "performance_events#create"
        post "ui_engagement_samples", to: "ui_engagement_samples#create"
        post "client_metrics", to: "client_metrics#create"
        get "cli_commands", to: "cli_commands#index"
        post "cli_commands/execute", to: "cli_commands#create"
        post "report_issue", to: "report_issue#create"
        get "slug_refs/:slug", to: "slug_refs#show", constraints: { slug: /[^\/]+/ }
        get "slugs/:slug", to: "slug_refs#show", constraints: { slug: /[^\/]+/ }
        get "workflows/:workflow_id/preview", to: "workflows#preview"
        get "workflows/:workflow_id/detail", to: "workflows#detail", constraints: { workflow_id: /\d+/ }
        get "sidebar_pages", to: "sidebar_pages#index"
        post "actions/discover", to: "actions#discover"
        post "actions/lookup", to: "actions#lookup"
        post "navigation/search", to: "navigation#search"
        post "navigation/resolve", to: "navigation#resolve"
        post "navigation/visit", to: "navigation#visit"
        patch "navigation/shortcuts", to: "navigation#shortcuts"
        post "navigation/favorites", to: "navigation#favorites"
        post "navigation/favorites/add", to: "navigation#add_favorite"
        post "navigation/favorites/remove", to: "navigation#remove_favorite"
        post "navigation/favorites/order", to: "navigation#order_favorites"
        get "ui_slots/profile/:id", to: "ui_slots#profile", constraints: { id: /\d+/ }
        get "ui_slots/instance", to: "ui_slots#instance"
        patch "sidebar_nav_order", to: "sidebar_nav_order#update"
        post "filters/usage", to: "filters#usage"
        resources :tags, only: %i[ index create update destroy ]
        resources :platform_identities, only: %i[ index destroy ] do
          collection do
            post :linking_token
          end
        end
        resources :smart_folders, only: %i[ create update destroy ]
        get "notifications", to: "notifications#index"
        get "widget_snapshot", to: "widget_snapshots#show"
        post "notifications/reconcile", to: "notifications#reconcile"
        post "notifications/mark_all_read", to: "notifications#mark_all_read"
        patch "notifications/:id/mark_read", to: "notifications#mark_read", constraints: { id: /\d+/ }
        get "notification_preferences", to: "notification_preferences#show"
        patch "notification_preferences", to: "notification_preferences#update"
        patch "user_time_zone", to: "user_time_zones#update"
        get "review_diff_settings", to: "review_diff_settings#show"
        patch "review_diff_settings", to: "review_diff_settings#update"
        patch "permission_hub_preferences", to: "permission_hub_preferences#update"
        resource :tours, only: [] do
          post :dismiss
          delete :reset
        end
        post "desktop/api_token", to: "desktop_tokens#create"
        resources :mobile_devices, only: %i[ index create ] do
          collection do
            delete :unregister
            post :test_notification
          end
        end
        resources :live_activities, only: %i[ create destroy ]
        resources :mcp_bridge_tokens, only: %i[ index create destroy ]
        resource :credentials, only: %i[ show update ] do
          get :options
          post :clear_credential
          post :test_credential
          post :test_github_token
          post :test_gemini_key
          post :test_claude_cli
          post :claude_oauth_start
          post :claude_oauth_exchange
          post :codex_oauth_start
          post :codex_oauth_exchange
          post "api_tokens", action: :create_api_token
          post "api_tokens/:id/rotate", action: :rotate_api_token, constraints: { id: /\d+/ }
          delete "api_tokens/:id", action: :revoke_api_token, constraints: { id: /\d+/ }
          post :rotate_api_token
          post :recheck_provider_availability
          post :override_provider_availability
          post :connect_onboarding_provider
          delete :revoke_api_token
          resources :documents, only: %i[ index create destroy ], controller: "credentials/documents" do
            member { get :file }
          end
        end
        resources :provider_accounts, only: %i[index create update destroy], param: :id do
          post :test, on: :member
        end
        get "credentials/provider_routing_rules", to: "provider_routing_rules#index"
        post "credentials/provider_routing_rules", to: "provider_routing_rules#create"
        post "credentials/provider_routing_rules/explain", to: "provider_routing_rules#explain"
        patch "credentials/provider_routing_rules/reorder", to: "provider_routing_rules#reorder"
        patch "credentials/provider_routing_rules/:id", to: "provider_routing_rules#update", constraints: { id: /\d+/ }
        delete "credentials/provider_routing_rules/:id", to: "provider_routing_rules#destroy", constraints: { id: /\d+/ }
        get "jobs/new", to: "direct_jobs#new"
        get "jobs/new/prompt_templates/:template_id", to: "direct_jobs#prompt_template", constraints: { template_id: /[a-z0-9-]+/ }
        get "jobs/graph", to: "jobs#graph"
        get "jobs", to: "jobs#index"
        post "jobs", to: "direct_jobs#create"
        get "jobs/:id/source", to: "jobs#source", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/source_diff", to: "jobs#source_diff", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/source_file", to: "jobs#source_file", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/source_file_diff", to: "jobs#source_file_diff", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/source_file_diff_download", to: "jobs#source_file_diff_download", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/source_image", to: "jobs#source_image", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/target_graph", to: "target_graphs#job", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/workflow_outcome_overrides", to: "workflow_outcome_overrides#index", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/workflow_outcome_overrides", to: "workflow_outcome_overrides#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/provider_routing_rules", to: "provider_routing_rules#index", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/provider_routing_rules", to: "provider_routing_rules#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/provider_routing_rules/explain", to: "provider_routing_rules#explain", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        patch "jobs/:job_id/provider_routing_rules/reorder", to: "provider_routing_rules#reorder", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        patch "jobs/:job_id/provider_routing_rules/:id", to: "provider_routing_rules#update", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        delete "jobs/:job_id/provider_routing_rules/:id", to: "provider_routing_rules#destroy", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        get "jobs/:job_id/diff_review_versions", to: "diff_review_versions#index", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/diff_review_versions/:id", to: "diff_review_versions#show", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        get "jobs/:id/timeline", to: "jobs#timeline", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/waterfall", to: "jobs#waterfall", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/workflows", to: "jobs#workflows", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/transcript", to: "jobs#transcript", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/diff", to: "jobs#diff", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/agent_conversation", to: "jobs#agent_conversation", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/agent_conversation/nodes/:node_id", to: "jobs#agent_conversation_node", constraints: { id: /[a-zA-Z0-9_-]+/, node_id: /[a-z_]+-\d+/ }
        get "jobs/:id/visual_evidence/:evidence_id", to: "jobs#visual_evidence", constraints: { id: /[a-zA-Z0-9_-]+/, evidence_id: /[a-f0-9-]+/i }
        get "jobs/:id/visual_evidence/:evidence_id/thumbnail", to: "jobs#visual_evidence_thumbnail", constraints: { id: /[a-zA-Z0-9_-]+/, evidence_id: /[a-f0-9-]+/i }
        get "jobs/:job_id/runs/:run_id", to: "jobs#run_summary",
          constraints: { job_id: /[1-9]\d*/, run_id: /[1-9]\d*/ }
        get "jobs/:job_id/runs/:run_id/artifacts", to: "jobs#run_artifacts", constraints: { job_id: /[a-zA-Z0-9_-]+/, run_id: /(?:\d+|latest)/ }
        get "jobs/:job_id/runs/:run_id/grade_log", to: "jobs#grade_log", constraints: { job_id: /[a-zA-Z0-9_-]+/, run_id: /\d+/ }
        get "jobs/:job_id/diff_review_comments", to: "diff_review_comments#index", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/diff_review_comments", to: "diff_review_comments#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/diff_review_comments/submit", to: "diff_review_comments#submit", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        patch "jobs/:job_id/diff_review_comments/:id", to: "diff_review_comments#update", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        delete "jobs/:job_id/diff_review_comments/:id", to: "diff_review_comments#destroy", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/diff_review_comments/:id/resolve", to: "diff_review_comments#resolve", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/diff_review_comments/:id/reply", to: "diff_review_comments#reply", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        patch "jobs/:job_id/priority", to: "jobs#update_priority", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        patch "jobs/:job_id/provider_setting", to: "jobs#update_provider_setting", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id", to: "jobs#show", constraints: { id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/pin", to: "job_pins#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        delete "jobs/:job_id/pin", to: "job_pins#destroy", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/attachments", to: "job_attachments#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/attachments/:id/file", to: "job_attachments#show", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        get "jobs/:job_id/attachments/:id/content", to: "job_attachments#content", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        delete "jobs/:job_id/attachments/:id", to: "job_attachments#destroy", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/tags", to: "job_metadata#add_tag", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        delete "jobs/:job_id/tags/:tag_id", to: "job_metadata#remove_tag", constraints: { job_id: /[a-zA-Z0-9_-]+/, tag_id: /\d+/ }
        post "jobs/:job_id/claim", to: "job_claims#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        delete "jobs/:job_id/claim", to: "job_claims#destroy", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/start_chat", to: "job_chats#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        patch "jobs/:job_id/owner", to: "job_claims#update_owner", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/dependencies", to: "job_metadata#add_dependency", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/dependency_options", to: "job_metadata#dependency_options", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        delete "jobs/:job_id/dependencies/:dependency_id", to: "job_metadata#remove_dependency", constraints: { job_id: /[a-zA-Z0-9_-]+/, dependency_id: /\d+/ }
        post "jobs/:job_id/epic_dependencies", to: "job_metadata#add_epic_dependency", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        delete "jobs/:job_id/epic_dependencies/:depends_on_epic_id", to: "job_metadata#remove_epic_dependency", constraints: { job_id: /[a-zA-Z0-9_-]+/, depends_on_epic_id: /\d+/ }
        patch "jobs/:job_id/stack_base", to: "job_metadata#stack_base", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/mark_valid", to: "job_metadata#mark_valid", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/start", to: "job_lifecycle#start", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/unland", to: "jobs#unland_plan", constraints: { id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:id/unland", to: "jobs#unland", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "epics/:id/unland", to: "epics#unland_plan", constraints: { id: /[a-zA-Z0-9_-]+/ }
        post "epics/:id/unland", to: "epics#unland", constraints: { id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/release_from_backlog", to: "job_lifecycle#release_from_backlog", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/move_to_backlog", to: "job_lifecycle#move_to_backlog", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/accept_triage", to: "job_lifecycle#accept_triage", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/override_planned_execution", to: "job_lifecycle#override_planned_execution", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/reject_triage", to: "job_lifecycle#reject_triage", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/run_again", to: "job_lifecycle#run_again", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/retry_implementation", to: "job_lifecycle#retry_implementation", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/restart", to: "job_lifecycle#restart", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/reset", to: "job_lifecycle#reset", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/cancel", to: "job_lifecycle#cancel", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/file_question_fix", to: "job_lifecycle#file_question_fix", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/workflows/:workflow_id/dismiss", to: "job_lifecycle#dismiss_workflow", constraints: { job_id: /[a-zA-Z0-9_-]+/, workflow_id: /\d+/ }
        post "jobs/:job_id/stop_landing", to: "job_lifecycle#stop_landing", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/repair", to: "job_lifecycle#repair", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/pause", to: "job_lifecycle#pause", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/unpause", to: "job_lifecycle#unpause", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/approve", to: "job_lifecycle#approve", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/unapprove", to: "job_lifecycle#unapprove", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/close_investigation", to: "job_lifecycle#close_investigation", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/reopen", to: "job_lifecycle#reopen", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/open_in_coding_mode", to: "job_coding_mode#open", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/open_in_local_mode", to: "job_lifecycle#open_in_local_mode", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/cancel_local_mode", to: "job_lifecycle#cancel_local_mode", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/preview", to: "job_preview#show", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/preview/logs", to: "job_preview#logs", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/preview", to: "job_preview#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        delete "jobs/:job_id/preview", to: "job_preview#destroy", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/deploy", to: "job_deploy#show", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/deploy", to: "job_deploy#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:id/chat_feedback", to: "jobs#chat_feedback", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:job_id/pending_feedback", to: "pending_feedback#index", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        get "jobs/:id/tabs/:tab", to: "jobs#tab", constraints: { id: /[a-zA-Z0-9_-]+/, tab: /summary|review|attachments|source/ }
        post "jobs/:job_id/pending_feedback/:id/apply", to: "pending_feedback#apply", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/pending_feedback/:id/ignore", to: "pending_feedback#ignore", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/pending_feedback/:id/replace", to: "pending_feedback#replace", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/pending_feedback/:id/retry", to: "pending_feedback#retry", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/workflow_warnings/:id/file_job", to: "workflow_warnings#file_job", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/workflow_warnings/:id/dismiss", to: "workflow_warnings#dismiss", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/workflow_warnings/:id/retry_review", to: "workflow_warnings#retry_review", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/workflow_warnings/:id/skip_review", to: "workflow_warnings#skip_review", constraints: { job_id: /[a-zA-Z0-9_-]+/, id: /\d+/ }
        post "jobs/:job_id/poll_feedback", to: "job_run_commands#poll_feedback", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/rebase", to: "job_run_commands#rebase", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/retry_pr_ingestion", to: "job_run_commands#retry_pr_ingestion", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/visual_review", to: "job_run_commands#run_visual_review", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/visual_diff", to: "job_run_commands#run_visual_diff", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/override_landing_blocker", to: "jobs#override_landing_blocker", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/recheck_pr_checks", to: "job_run_commands#recheck_pr_checks", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/ref_movement_actions", to: "job_ref_movement_actions#create", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "repositories/:repository_id/ref_movement_actions", to: "repository_ref_movement_actions#create"
        post "repositories/:id/deploy", to: "repository_deploys#create", constraints: { id: /\d+/ }
        post "jobs/:job_id/check_mergeability", to: "job_run_commands#check_mergeability", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/resume", to: "job_run_commands#resume", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
        post "jobs/:job_id/runs/:run_id/stop", to: "job_run_commands#stop_run", constraints: { job_id: /[a-zA-Z0-9_-]+/, run_id: /\d+/ }
        post "jobs/:job_id/runs/:run_id/diagnose", to: "job_run_commands#diagnose", constraints: { job_id: /[a-zA-Z0-9_-]+/, run_id: /\d+/ }
        post "jobs/:job_id/workflows/:workflow_id/retry_step", to: "job_run_commands#retry_step", constraints: { job_id: /[a-zA-Z0-9_-]+/, workflow_id: /\d+/ }
        post "jobs/:job_id/workflows/:workflow_id/push_commits", to: "job_run_commands#push_commits", constraints: { job_id: /[a-zA-Z0-9_-]+/, workflow_id: /\d+/ }
        post "jobs/:job_id/workflows/:workflow_id/force_push_branch", to: "job_run_commands#force_push_branch", constraints: { job_id: /[a-zA-Z0-9_-]+/, workflow_id: /\d+/ }
        post "jobs/:job_id/workflows/:workflow_id/discard_branch_output", to: "job_run_commands#discard_branch_output", constraints: { job_id: /[a-zA-Z0-9_-]+/, workflow_id: /\d+/ }
        get "epics", to: "epics#index"
        get "epics/graph", to: "epics#graph"
        get "epics/new", to: "epics#new"
        get "epics/:id/preview", to: "epics#preview", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "epics/:id/history", to: "epics#history", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "epics/:id/dependencies", to: "epics#dependency_detail", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "epics/:id/provider_availability", to: "epics#provider_availability", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "epics/:id", to: "epics#show", constraints: { id: /[a-zA-Z0-9_-]+/ }
        get "epics/:id/edit", to: "epics#edit", constraints: { id: /[a-zA-Z0-9_-]+/ }
        post "epics", to: "epics#create"
        patch "epics/:id", to: "epics#update", constraints: { id: /[a-zA-Z0-9_-]+/ }
        patch "epics/:id/archive", to: "epics#archive", constraints: { id: /[a-zA-Z0-9_-]+/ }
        patch "epics/:id/claim", to: "epics#claim", constraints: { id: /[a-zA-Z0-9_-]+/ }
        patch "epics/:id/unclaim", to: "epics#unclaim", constraints: { id: /[a-zA-Z0-9_-]+/ }
        patch "epics/:id/reassign", to: "epics#reassign", constraints: { id: /[a-zA-Z0-9_-]+/ }
        patch "epics/:id/state", to: "epics#update_state", constraints: { id: /[a-zA-Z0-9_-]+/ }
        post "epics/:id/start", to: "epics#start", constraints: { id: /[a-zA-Z0-9_-]+/ }
        post "epics/:id/dependencies", to: "epics#add_dependency", constraints: { id: /[a-zA-Z0-9_-]+/ }
        delete "epics/:id/dependencies/:depends_on_epic_id", to: "epics#remove_dependency", constraints: { id: /[a-zA-Z0-9_-]+/, depends_on_epic_id: /\d+/ }
        get "filters/fk_options", to: "filters#fk_options"
        get "filters/schema", to: "filters#schema"
        get "filters/suggestions", to: "filters#suggestions"
        get "users/invitable", to: "users#invitable"
        get "dashboard", to: "dashboard#show"
        get "landing_lanes", to: "landing_lanes#show"
        get "dashboard/controls", to: "dashboard#controls"
        get "permission_requests", to: "permission_requests#index"
        get "permission_requests/count", to: "permission_requests#count"
        get "permission_requests/:id", to: "permission_requests#show", constraints: { id: /\d+/ }
        post "permission_requests/batch_decide", to: "permission_requests#batch_decide"
        post "permission_requests/:id/decide", to: "permission_requests#decide", constraints: { id: /\d+/ }
        post "permission_requests/:id/items/:item_id/smart_decision", to: "permission_requests#smart_decide", constraints: { id: /\d+/, item_id: /\d+/ }
        delete "permission_requests/:id", to: "permission_requests#dismiss", constraints: { id: /\d+/ }
        patch "dashboard/preferences", to: "dashboard#preferences"
        post "dashboard/landing_pause", to: "dashboard#landing_pause"
        post "dashboard/jobs/bulk", to: "dashboard#bulk_jobs"
        post "dashboard/epics/bulk", to: "dashboard#bulk_epics"
        patch "dashboard/epics/:id/auto_approval", to: "dashboard#epic_auto_approval", constraints: { id: /\d+/ }
        get "chats", to: "chats#index"
        get "chats/new", to: "chats#new"
        get "chats/more", to: "chats#more"
        get "chats/search", to: "chats#search"
        get "chats/search/messages", to: "chats#search_messages"
        get "shared_chats/:token", to: "shared_chats#show"
        get "shared_chats/:token/messages/:message_id/attachments/:index", to: "shared_chats#attachment", constraints: { message_id: /\d+/, index: /\d+/ }
        get "settings/hidden_chats", to: "chats#hidden"
        post "chats", to: "chats#create"
        # Panels outside the chat they were opened in: a plugin listing them on
        # its own page needs the same content and the same access rule.
        get "preview_panels/:id", to: "preview_panels#show", constraints: { id: /\d+/ }
        patch "preview_panels/:id", to: "preview_panels#update", constraints: { id: /\d+/ }
        get "preview_panels/:id/export", to: "preview_panels#export", constraints: { id: /\d+/ }
        get "preview_panels/:id/files/*path", to: "preview_panels#file", constraints: { id: /\d+/ }, format: false
        post "preview_panels/:id/token", to: "preview_panels#token", constraints: { id: /\d+/ }
        get "repositories/:repository_id/preview_preference", to: "repository_preview_preferences#show", constraints: { repository_id: /\d+/ }
        patch "repositories/:repository_id/preview_preference", to: "repository_preview_preferences#update", constraints: { repository_id: /\d+/ }
        # Capability broker for interactive previews. Called only by trusted
        # Syrus chrome with a signed preview token; see preview_panels.md.
        post "preview_capabilities/check", to: "preview_capabilities#check"
        post "preview_capabilities/grants", to: "preview_capabilities#create"
        post "preview_capabilities/use", to: "preview_capabilities#use"
        post "preview_capabilities/fetch", to: "preview_capabilities#fetch"
        get "preview_capabilities/grants", to: "preview_capabilities#index"
        delete "preview_capabilities/grants/:id", to: "preview_capabilities#destroy", constraints: { id: /\d+/ }
        delete "preview_capabilities/sessions/:viewer_id", to: "preview_capabilities#end_session", constraints: { viewer_id: /[0-9a-f]{16,32}/ }
        post "chats/onboarding", to: "chats#onboarding"
        get "chats/:id", to: "chats#show", constraints: { id: /\d+/ }
        get "chats/:id/mentionables", to: "chats#mentionables", constraints: { id: /\d+/ }
        patch "chats/:id", to: "chats#update", constraints: { id: /\d+/ }
        delete "chats/:id", to: "chats#destroy", constraints: { id: /\d+/ }
        get "chats/:id/preview", to: "chats#preview", constraints: { id: /\d+/ }
        get "chats/:id/messages", to: "chats#messages", constraints: { id: /\d+/ }
        get "chats/:id/messages/:message_id/content", to: "chats#full_message_content", constraints: { id: /\d+/, message_id: /\d+/ }
        post "chats/:chat_id/participants", to: "chat_participants#create", constraints: { chat_id: /\d+/ }
        post "chats/:chat_id/attachments", to: "chat_attachments#create", constraints: { chat_id: /\d+/ }
        get "chats/:chat_id/attachments/:id/file", to: "chat_attachments#show", constraints: { chat_id: /\d+/, id: /\d+/ }
        delete "chats/:chat_id/participants/:user_id", to: "chat_participants#destroy", constraints: { chat_id: /\d+/, user_id: /\d+/ }
        get "chats/:chat_id/shares", to: "chat_shares#index", constraints: { chat_id: /\d+/ }
        post "chats/:chat_id/shares", to: "chat_shares#create", constraints: { chat_id: /\d+/ }
        delete "chats/:chat_id/shares/:id", to: "chat_shares#destroy", constraints: { chat_id: /\d+/, id: /\d+/ }
        get "chats/:chat_id/share_candidates", to: "chat_shares#candidates", constraints: { chat_id: /\d+/ }
        post "chats/:chat_id/speech_to_text", to: "speech_to_text#create", constraints: { chat_id: /\d+/ }
        post "chats/:chat_id/speech_to_text/stream", to: "speech_to_text#stream", constraints: { chat_id: /\d+/ }
        get  "chats/:chat_id/local_daemon_session", to: "local_daemon_sessions#show",    constraints: { chat_id: /\d+/ }
        post "chats/:chat_id/local_daemon_session", to: "local_daemon_sessions#create",   constraints: { chat_id: /\d+/ }
        delete "chats/:chat_id/local_daemon_session", to: "local_daemon_sessions#destroy", constraints: { chat_id: /\d+/ }
        get "chats/:chat_id/job_status", to: "chat_job_status#show", constraints: { chat_id: /\d+/ }
        patch "chats/:id/mark_read", to: "chats#mark_read", constraints: { id: /\d+/ }
        patch "chats/:id/mark_unread", to: "chats#mark_unread", constraints: { id: /\d+/ }
        patch "chats/:id/hide", to: "chats#hide", constraints: { id: /\d+/ }
        patch "chats/:id/unarchive", to: "chats#unarchive", constraints: { id: /\d+/ }
        patch "chats/:id/unhide", to: "chats#unhide", constraints: { id: /\d+/ }
        post "chats/:id/rename", to: "chats#rename", constraints: { id: /\d+/ }
        patch "chats/:id/rename", to: "chats#rename", constraints: { id: /\d+/ }
        post "chats/:id/branch", to: "chats#branch", constraints: { id: /\d+/ }
        post "chats/:id/share", to: "chats#share", constraints: { id: /\d+/ }
        delete "chats/:id/messages", to: "chats#clear_messages", constraints: { id: /\d+/ }
        post "chats/:id/message", to: "chats#message", constraints: { id: /\d+/ }
        get "chats/:id/message_delivery", to: "chats#message_delivery", constraints: { id: /\d+/ }
        post "chats/:id/queued_messages", to: "chats#enqueue_message", constraints: { id: /\d+/ }
        post "chats/:id/scheduled_messages", to: "chats#create_scheduled_message", constraints: { id: /\d+/ }
        post "chats/:id/retry_turn", to: "chats#retry_turn", constraints: { id: /\d+/ }
        patch "chats/:id/queued_messages/:queued_message_id", to: "chats#update_queued_message", constraints: { id: /\d+/, queued_message_id: /\d+/ }
        delete "chats/:id/queued_messages/:queued_message_id", to: "chats#destroy_queued_message", constraints: { id: /\d+/, queued_message_id: /\d+/ }
        post "chats/:id/scratchpad_items", to: "chats#create_scratchpad_item", constraints: { id: /\d+/ }
        patch "chats/:id/scratchpad_items/reorder", to: "chats#reorder_scratchpad_items", constraints: { id: /\d+/ }
        patch "chats/:id/scratchpad_items/:item_id", to: "chats#update_scratchpad_item", constraints: { id: /\d+/, item_id: /\d+/ }
        delete "chats/:id/scratchpad_items/:item_id", to: "chats#destroy_scratchpad_item", constraints: { id: /\d+/, item_id: /\d+/ }
        post "chats/:id/agent_questions/:agent_question_id/answer", to: "chats#answer_agent_question", constraints: { id: /\d+/, agent_question_id: /\d+/ }
        get "agent_questions", to: "agent_questions#index"
        post "agent_questions/:id/answer", to: "agent_questions#answer", constraints: { id: /\d+/ }
        get "chats/:id/goal", to: "chats#show_goal", constraints: { id: /\d+/ }
        put "chats/:id/goal", to: "chats#upsert_goal", constraints: { id: /\d+/ }
        patch "chats/:id/goal", to: "chats#upsert_goal", constraints: { id: /\d+/ }
        post "chats/:id/goal/pause", to: "chats#pause_goal", constraints: { id: /\d+/ }
        post "chats/:id/goal/resume", to: "chats#resume_goal", constraints: { id: /\d+/ }
        post "chats/:id/goal/stop", to: "chats#stop_goal", constraints: { id: /\d+/ }
        post "chats/:id/goal/complete", to: "chats#complete_goal", constraints: { id: /\d+/ }
        post "chats/:id/goal/block", to: "chats#block_goal", constraints: { id: /\d+/ }
        post "chats/:id/stop", to: "chats#stop", constraints: { id: /\d+/ }
        post "chats/:id/daemon_connection", to: "chats#daemon_connection", constraints: { id: /\d+/ }
        post "chats/:id/switch_provider", to: "chats#switch_provider", constraints: { id: /\d+/ }
        get "chats/:id/bookmarks", to: "chats#bookmarks", constraints: { id: /\d+/ }
        post "chats/:id/bookmarks", to: "chats#create_bookmark", constraints: { id: /\d+/ }
        get "chats/:id/pins", to: "chats#pins", constraints: { id: /\d+/ }
        post "chats/:id/pins", to: "chats#create_pin", constraints: { id: /\d+/ }
        delete "chats/:id/pins/:message_id", to: "chats#destroy_pin", constraints: { id: /\d+/, message_id: /\d+/ }
        get "chats/:id/media", to: "chats#media", constraints: { id: /\d+/ }
        get "chats/:id/media/typed_artifacts/:artifact_type", to: "chats#media_typed_artifact", constraints: { id: /\d+/ }
        get "chats/:id/media/chat_images/:document_id/thumbnail", to: "chats#media_chat_image_thumbnail", constraints: { id: /\d+/, document_id: /\d+/ }
        get "chats/:id/media/chat_images/:document_id/file", to: "chats#media_chat_image", constraints: { id: /\d+/, document_id: /\d+/ }
        delete "chats/:id/preview_panels/:panel_id", to: "chats#close_preview_panel", constraints: { id: /\d+/, panel_id: /\d+/ }
        patch "chats/:id/preview_panels/:panel_id", to: "chats#update_preview_panel", constraints: { id: /\d+/, panel_id: /\d+/ }
        get "chats/:id/preview_panels/:panel_id/export", to: "chats#export_preview_panel", constraints: { id: /\d+/, panel_id: /\d+/ }
        get "chats/:id/preview_panels/:panel_id/files/*path", to: "chats#preview_panel_file", constraints: { id: /\d+/, panel_id: /\d+/ }, format: false
        post "chats/:id/preview_panels/:panel_id/token", to: "chats#preview_panel_token", constraints: { id: /\d+/, panel_id: /\d+/ }
        get "chats/:id/proposals/search", to: "chats#search_proposals", constraints: { id: /\d+/ }
        get "chats/:id/proposals/:proposal_id", to: "chats#proposal", constraints: { id: /\d+/, proposal_id: /\d+/ }
        patch "chats/:id/proposals/:proposal_id", to: "chats#update_proposal", constraints: { id: /\d+/, proposal_id: /\d+/ }
        post "chats/:id/proposal_batches", to: "chats#create_proposal_batch", constraints: { id: /\d+/ }
        get "chats/:id/proposal_batches/:batch_id", to: "chats#proposal_batch", constraints: { id: /\d+/, batch_id: /\d+/ }
        post "chats/:id/proposals/:proposal_id/confirm", to: "chats#confirm_proposal", constraints: { id: /\d+/, proposal_id: /\d+/ }
        post "chats/:id/proposals/:proposal_id/reject", to: "chats#reject_proposal", constraints: { id: /\d+/, proposal_id: /\d+/ }
        post "chats/:id/pending_actions/:pending_action_id/confirm", to: "chats#confirm_pending_action", constraints: { id: /\d+/, pending_action_id: /\d+/ }
        post "chats/:id/pending_actions/:pending_action_id/authorization_items/:item_id/decision", to: "chats#decide_authorization_item", constraints: { id: /\d+/, pending_action_id: /\d+/, item_id: /\d+/ }
        post "chats/:id/pending_actions/:pending_action_id/authorization_items/:item_id/smart_decision", to: "chats#smart_decide_authorization_item", constraints: { id: /\d+/, pending_action_id: /\d+/, item_id: /\d+/ }
        patch "chats/:id/pending_actions/:pending_action_id", to: "chats#update_pending_action", constraints: { id: /\d+/, pending_action_id: /\d+/ }
        post "chats/:id/pending_actions/:pending_action_id/reject", to: "chats#destroy_pending_action", constraints: { id: /\d+/, pending_action_id: /\d+/ }
        delete "chats/:id/pending_actions/:pending_action_id", to: "chats#destroy_pending_action", constraints: { id: /\d+/, pending_action_id: /\d+/ }
        post "chats/:id/pending_action_groups/:pending_action_group_id/confirm", to: "chats#confirm_pending_action_group", constraints: { id: /\d+/, pending_action_group_id: /\d+/ }
        post "chats/:id/pending_action_groups/:pending_action_group_id/reject", to: "chats#reject_pending_action_group", constraints: { id: /\d+/, pending_action_group_id: /\d+/ }
        delete "chats/:id/pending_action_groups/:pending_action_group_id", to: "chats#destroy_pending_action_group", constraints: { id: /\d+/, pending_action_group_id: /\d+/ }
        post "chats/:id/coding_handoff", to: "chats#create_coding_handoff", constraints: { id: /\d+/ }
        delete "chats/:id/coding_checkout", to: "chats#cancel_coding_checkout", constraints: { id: /\d+/ }
        get "chats/:id/coding_files", to: "chats#coding_files", constraints: { id: /\d+/ }
        post "chats/:id/coding_relay_refresh", to: "chats#coding_relay_refresh", constraints: { id: /\d+/ }
        get "chats/:id/coding_commits", to: "chats#coding_commits", constraints: { id: /\d+/ }
        get "chats/:id/coding_file", to: "chats#coding_file", constraints: { id: /\d+/ }
        get "chats/:id/coding_file_preview", to: "chats#coding_file_preview", constraints: { id: /\d+/ }
        post "chats/:id/coding_html_preview", to: "chats#coding_html_preview", constraints: { id: /\d+/ }
        get "chats/:id/coding_diff", to: "chats#coding_diff", constraints: { id: /\d+/ }
        get "chats/:id/source_file", to: "chats#source_file", constraints: { id: /\d+/ }
        get "chats/:id/source_file/raw", to: "chats#source_file_raw", constraints: { id: /\d+/ }
        post "chats/:chat_id/shell_commands", to: "chat_shell_commands#create", constraints: { chat_id: /\d+/ }
        post "chats/:chat_id/shell_commands/:id/cancel", to: "chat_shell_commands#cancel", constraints: { chat_id: /\d+/, id: /\d+/ }
        get "chats/:chat_id/runtime_sessions", to: "runtime_sessions#index", constraints: { chat_id: /\d+/ }
        get "chats/:chat_id/runtime_sessions/:id", to: "runtime_sessions#show", constraints: { chat_id: /\d+/, id: /\d+/ }
        get "chats/:chat_id/runtime_sessions/:id/logs", to: "runtime_sessions#logs", constraints: { chat_id: /\d+/, id: /\d+/ }
        get "chats/:chat_id/runtime_sessions/:id/frame", to: "runtime_sessions#frame", constraints: { chat_id: /\d+/, id: /\d+/ }
        get "chats/:chat_id/runtime_sessions/:id/stream", to: "runtime_sessions#stream", constraints: { chat_id: /\d+/, id: /\d+/ }
        post "chats/:chat_id/runtime_sessions/:id/capture", to: "runtime_sessions#capture", constraints: { chat_id: /\d+/, id: /\d+/ }
        post "chats/:chat_id/runtime_sessions/:id/take_control", to: "runtime_sessions#take_control", constraints: { chat_id: /\d+/, id: /\d+/ }
        post "chats/:chat_id/runtime_sessions/:id/release_control", to: "runtime_sessions#release_control", constraints: { chat_id: /\d+/, id: /\d+/ }
        post "chats/:chat_id/runtime_sessions/:id/renew_control", to: "runtime_sessions#renew_control", constraints: { chat_id: /\d+/, id: /\d+/ }
        post "chats/:chat_id/runtime_sessions/:id/input", to: "runtime_sessions#input", constraints: { chat_id: /\d+/, id: /\d+/ }
        get "repositories/new", to: "repositories#new"
        get "repositories/:id/edit", to: "repositories#edit", constraints: { id: /\d+/ }
        get "repositories/owners", to: "repositories#owners"
        get "repositories/repos", to: "repositories#repos"
        get "repositories/branches", to: "repositories#branches"
        resources :repositories, only: %i[ index show create update ] do
          member do
            post :poll
            post :archive
            post :unarchive
            post :release_needs_triage_job
            post :resume_landing
            post :sync_fork
            get :readiness
            get :readiness_probe, action: :readiness_probe_status
            post :readiness_probe
            post :override_readiness_probe
            get :target_graph, to: "target_graphs#repository"
          end
          post "recommendations/:recommendation_id", to: "repository_recommendations#create"
          resources :memberships, controller: "repository_memberships", only: %i[ index create update destroy ]
          resources :team_grants, controller: "repository_team_grants", only: %i[ create update destroy ]
          resources :final_approvers, controller: "repository_final_approvers", only: %i[ index create destroy ]
          resources :provider_routing_rules, controller: "provider_routing_rules", only: %i[ index create update destroy ] do
            collection do
              patch :reorder
              post :explain
            end
          end
        end
        resources :teams, only: %i[ index show create update destroy ] do
          resources :memberships, controller: "team_memberships", only: %i[ create update destroy ]
        end
        get "repositories/:id/cognitive_debt", to: "repositories#cognitive_debt", constraints: { id: /\d+/ }
        get "repositories/:id/jobs", to: "repositories#jobs", constraints: { id: /\d+/ }
        get "repositories/:id/delivery", to: "repositories#delivery", constraints: { id: /\d+/ }
        get "repositories/:id/syrus_yml", to: "repositories#syrus_yml", constraints: { id: /\d+/ }
        get "repositories/:repository_id/plugin_tabs", to: "repository_plugin_tabs#index"
        get "repositories/:repository_id/preview", to: "repository_preview#show", constraints: { repository_id: /\d+/ }
        get "repositories/:repository_id/preview/logs", to: "repository_preview#logs", constraints: { repository_id: /\d+/ }
        post "repositories/:repository_id/preview", to: "repository_preview#create", constraints: { repository_id: /\d+/ }
        delete "repositories/:repository_id/preview", to: "repository_preview#destroy", constraints: { repository_id: /\d+/ }
        get "workflows/:workflow_id/visual_artifact", to: "workflows#visual_artifact", constraints: { workflow_id: /\d+/ }
        get "workflows/:workflow_id/target_graph", to: "target_graphs#workflow", constraints: { workflow_id: /\d+/ }
        get "repositories/:repository_id/input_sources/:type", to: "input_sources#show"
        patch "repositories/:repository_id/input_sources/:type", to: "input_sources#update"
        get "repositories/:repository_id/documents/:document_id", to: "repository_documents#show",
          constraints: { repository_id: /[1-9]\d*/, document_id: /[1-9]\d*/ }
        get "repositories/:repository_id/documents", to: "repository_documents#index"
        post "repositories/:repository_id/documents", to: "repository_documents#create"
        get "repository_documents/:id/file", to: "repository_documents#file"
        delete "repository_documents/:id", to: "repository_documents#destroy"
        get "repositories/:repository_id/skills", to: "skills#index"
        post "repositories/:repository_id/skills", to: "skills#create"
        get "maintenance_tasks/sidebar", to: "maintenance_tasks#sidebar"
        resources :approval_delegations, only: %i[ index create ] do
          member { post :revoke }
        end
        scope :permission_rule_drafts, controller: :permission_rule_drafts, as: :permission_rule_drafts do
          get :options
          post :from_request
          post :preview
          post :apply
        end
        resources :permission_rules, only: %i[ index create ] do
          collection do
            get :catalog
            post :preview_profile
            post :apply_profile
            post :apply_starting_profile
            get :history
            post :apply_preset
            post :preview_bulk
            post :bulk
          end
          member do
            patch :update
            post :revoke
          end
        end

        namespace :admin do
          post "recovery/preview", to: "recovery#preview"
          post "recovery/submit", to: "recovery#submit"
          get "runs/:run_id/transcript/events/:event_index", to: "transcripts#event"
          get "overview", to: "overview#show"
          get "worker_health", to: "worker_health#show"
          get "macos_worker_update", to: "macos_worker_updates#desired"
          post "macos_worker_update/report", to: "macos_worker_updates#report"
          get "macos_worker_update/artifact", to: "macos_worker_updates#artifact"
          post "macos_worker_update/advance", to: "macos_worker_updates#advance"
          post "macos_worker_update/drain", to: "macos_worker_updates#drain"
          post "macos_worker_update/clear", to: "macos_worker_updates#clear"
          post "macos_worker_update/force_terminate", to: "macos_worker_updates#force_terminate"
          get "plugins", to: "plugins#index"
          get "plugin_convergence", to: "plugin_convergence#show"
          post "plugins/:name/enable", to: "plugins#enable", constraints: { name: /[^\/]+/ }
          post "plugins/:name/disable", to: "plugins#disable", constraints: { name: /[^\/]+/ }
          post "plugins/:name/clear_quarantine", to: "plugins#clear_quarantine", constraints: { name: /[^\/]+/ }
          get "plugins/:name/config", to: "plugins#show_config", constraints: { name: /[^\/]+/ }
          patch "plugins/:name/config", to: "plugins#update_config", constraints: { name: /[^\/]+/ }
          get "plugins/:name", to: "plugins#show", constraints: { name: /[^\/]+/ }
          get "plugin_installer", to: "plugin_installer#index"
          get "plugin_installer/catalog", to: "plugin_installer#catalog"
          get "plugin_installer/registries", to: "plugin_installer#registries"
          post "plugin_installer/registries", to: "plugin_installer#create_registry"
          patch "plugin_installer/registries/:id", to: "plugin_installer#update_registry"
          delete "plugin_installer/registries/:id", to: "plugin_installer#destroy_registry"
          delete "plugin_installer/changes/:id", to: "plugin_installer#discard"
          delete "plugin_installer/releases/:id", to: "plugin_installer#destroy_release"
          post "plugin_installer/apply", to: "plugin_installer#apply"
          post "plugin_installer/publish", to: "plugin_installer#publish"
          post "plugin_installer/stage", to: "plugin_installer#stage"
          post "plugin_installer/stage_remove", to: "plugin_installer#stage_remove"
          post "plugin_installer/stage_release", to: "plugin_installer#stage_release"
          post "plugin_installer/changes/:id/confirm", to: "plugin_installer#confirm"
          get "plugin_installer/lockfile", to: "plugin_installer#export_lockfile"
          post "plugin_installer/lockfile", to: "plugin_installer#import_lockfile"
          get "plugin_pages", to: "plugin_pages#index"
          get "plugin_services", to: "plugin_services#index"
          get "queue/:tab", to: "queue#show", as: :queue, constraints: { tab: /active|pending|failed|recurring|workers/ }
          post "queue/reap_stale_runs", to: "queue#reap_stale_runs"
          get "stuck", to: "stuck#index"
          %w[force_fail override_dependencies release_hold revoke_invitation pause_user resume_user
             start_task pause_task resume_task cancel_task dismiss_task cleanup_workspace retry_step
             probe_provider probe_options].each do |operation|
            post "operations/#{operation}", to: "operations##{operation}"
          end
          post "provider_routing_holds/:id/release", to: "provider_routing_holds#release"
          post "jobs/:job_id/dependencies/override", to: "job_metadata#override_dependencies", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
          post "jobs/:job_id/force_fail", to: "job_lifecycle#force_fail", constraints: { job_id: /[a-zA-Z0-9_-]+/ }
          get "activity", to: "workflow_activity#index"
          get "work_units", to: "work_units#index"
          resources :maintenance_tasks, only: %i[ index show ] do
            collection do
              post :discover
            end
            member do
              post :start
              post :pause
              post :resume
              post :cancel
              post :dismiss
            end
          end
          get "reconciler_activity", to: "reconciler_activity#index"
          get "browser_errors", to: "browser_errors#index"
          get "browser_errors/controls", to: "browser_errors#controls"
          get "browser_errors/:id", to: "browser_errors#show", constraints: { id: /\d+/ }
          get "backend_exceptions", to: "backend_exceptions#index"
          get "backend_exceptions/controls", to: "backend_exceptions#controls"
          get "backend_exceptions/:id", to: "backend_exceptions#show", constraints: { id: /\d+/ }
          get "github_app/register", to: "github_app#register"
          get "github_app/confirm", to: "github_app#confirm"
          post "github_app/sync_installations", to: "github_app#sync_installations"
          resources :processes, only: %i[ index show ], controller: "spawned_processes" do
            member do
              post :kill
            end
          end
          get "runs/:run_id/transcript", to: "transcripts#show"
          get "mcp_tool_usage", to: "mcp_tool_usage#show"
          get "permission_parity", to: "permission_parity#show"
          resources :users, only: %i[ index show update ] do
            member do
              post :pause_scheduling
              post :unpause_scheduling
            end
          end
          get  "console", to: "console#show"
          post "console/pause_polling", to: "console#pause_polling"
          post "console/unpause_polling", to: "console#unpause_polling"
          post "console/pause_runs", to: "console#pause_runs"
          post "console/unpause_runs", to: "console#unpause_runs"
          post "console/enable_permission_enforcement", to: "console#enable_permission_enforcement"
          post "console/disable_permission_enforcement", to: "console#disable_permission_enforcement"
          post "console/clear_github_cache", to: "console#clear_github_cache"
          post "restart", to: "restart#create"
          get "installations", to: "installations#index"
          get "installations/diagnostic", to: "installations#diagnostic"
          post "installations/refresh", to: "installations#refresh"
          resources :invitations, only: %i[ index create destroy ]
          resources :features, only: %i[ index update ], param: :slug
          get "settings", to: "settings#show"
          patch "settings", to: "settings#update"
          post "settings/clear_secret", to: "settings#clear_secret"
          get "retention_settings", to: "retention_settings#show"
          patch "retention_settings", to: "retention_settings#update"
          get "environment_policy", to: "environment_policy#show"
          patch "environment_policy", to: "environment_policy#update"
          resources :release_operations, only: [] do
            collection do
              post :review
              post :stage_removal
              post :stage_release
              post :discard_changes
              post :cancel_build
              post :publish_worker
              post :activate
              post :advance
              post :drain
              post :clear_rollout
              post :force_terminate
              post :promote
              post :rollback
              post :revoke
              post :support
            end
          end
          get "runtime_images", to: "runtime_images#show"
          post "runtime_images/reconcile", to: "runtime_images#reconcile"
          get "runtime_images/audit.csv", to: "runtime_images#audit", defaults: { format: :csv }
          resources :runtime_image_build_network_rules, only: %i[index create update destroy]
          resources :retention_archives, only: %i[ index ] do
            member do
              get :download
            end
          end
          post "platform_polling/start", to: "platform_polling#start"
        end
        match "*plugin_route", to: "plugin_routes#show", via: :all, constraints: lambda { |request|
          PluginRouteResolver.declared_api_route?(request, controller_prefix: "api/v1/app/")
        }
      end

      namespace :admin do
        get "plugin_desired_state", to: "plugin_desired_state#show"
        post "plugin_desired_state/apply", to: "plugin_desired_state#apply"
        # `#show` returns the deep-nested Job state (workflows + steps
        # + runs + diagnostics + provider_session metadata). `#index`
        # is a compact list — supports `?pr_number=`, `?issue_number=`,
        # `?repo=owner/name`, `?state=` to find a Job from external
        # references (a GH PR url, an issue link, etc.) so the agent
        # doesn't have to know the Syrus internal Job ID up front.
        resources :jobs, only: %i[ show index create ] do
          member do
            post :force_fail
          end
        end

        # Chat transcript diagnostics. `#index` is compact so an
        # admin API client can find recent sessions; `#show` returns
        # paginated raw chat messages with tool calls/results intact.
        resources :chats, only: %i[ show index ]

        # Epic read API. `#index` is compact (filter via ?state=,
        # ?repo=owner/name, ?user=, ?has_unfinished_children=true);
        # `#show` returns the full epic with child jobs + dependency
        # edges + pending dependency refs.
        resources :epics, only: %i[ show index create ]

        post "pending_actions/invoke", to: "pending_actions#invoke"

        # Compact list of Runs for cross-Job investigations
        # ("show me everything that failed in the last hour"
        # without walking each Job's response). Filters via
        # ?state, ?since, ?trigger_kind, ?job_id; default ordering
        # is most-recently-finished first. Pagination via ?page +
        # ?per (max 100).
        # Read-only, id-windowed bulk export for external delivery-flow
        # dashboards (see Admin::FlowExport).
        get "flow_export/:dataset", to: "flow_export#show"

        get "runs", to: "runs#index"
        get "runs/:run_id/artifacts", to: "runs#artifacts"

        # Transcripts. Paginated event stream via ?page= + ?per=,
        # plus a raw-JSONL pass-through.
        get "runs/:run_id/transcript",     to: "transcripts#show"
        get "runs/:run_id/transcript/events/:event_index", to: "transcripts#event"
        get "runs/:run_id/transcript/raw", to: "transcripts#raw"
        get "mcp_tool_usage",              to: "mcp_tool_usage#show"
        get "permission_parity",           to: "permission_parity#show"

        # Queue introspection for external admin API clients.
        get  "queue/active",              to: "queue#active"
        get  "queue/pending",             to: "queue#pending"
        get  "queue/failed",              to: "queue#failed"
        get  "queue/recurring",           to: "queue#recurring"
        get  "queue/workers",             to: "queue#workers"
        post "queue/reap_stale_runs",     to: "queue#reap_stale_runs"

        # Overview + stuck list (mirror F).
        get "overview", to: "overview#show"
        get "stuck",    to: "overview#stuck"
        get "activity", to: "workflow_activity#index"
        get "reconciler_activity", to: "reconciler_activity#index"
        # Invariant monitor: live evaluation of every invariant check.
        get "invariants", to: "invariants#index"
        resources :provider_probes, only: %i[create show]
        get "browser_errors", to: "browser_errors#index"
        get "backend_exceptions", to: "backend_exceptions#index"
        get "worker_health", to: "worker_health#show"
        get "plugins",  to: "plugins#index"
        post "plugins/:name/enable", to: "plugins#enable", constraints: { name: /[^\/]+/ }
        post "plugins/:name/disable", to: "plugins#disable", constraints: { name: /[^\/]+/ }
        get "plugins/:name/config", to: "plugins#show_config", constraints: { name: /[^\/]+/ }
        patch "plugins/:name/config", to: "plugins#update_config", constraints: { name: /[^\/]+/ }
        # Operator console kill switches.
        get  "console",                 to: "console#show"
        post "console/pause_polling",   to: "console#pause_polling"
        post "console/unpause_polling", to: "console#unpause_polling"
        post "console/pause_runs",      to: "console#pause_runs"
        post "console/unpause_runs",    to: "console#unpause_runs"
        post "console/enable_permission_enforcement",  to: "console#enable_permission_enforcement"
        post "console/disable_permission_enforcement", to: "console#disable_permission_enforcement"

        # Read-only AppSetting values (non-secret) with registry metadata.
        get "settings", to: "settings#show"

        # Poison-pill restart — writes a Rails.cache timestamp that every
        # web/worker process independently polls for (see RestartWatcher).
        # Body: { component: "web" | "worker" | "all", force: true }.
        post "restart", to: "restart#create"

        # Per-instance version info — returns the SHA + role of the
        # pod handling THIS request (`request_handler`) plus every
        # other live instance (`instances`) with a fresh heartbeat.
        # Use to verify a deploy has finished rolling: during a
        # rolling deploy you'll see both old + new SHAs simultaneously.
        get "version", to: "versions#index"

        # User directory for external admin API clients.
        resources :users, only: %i[ index show ]

        # Workflow control — the same mutations the HTML admin UI
        # exposes, but available programmatically. The :show action
        # returns one Workflow's full state (steps + runs +
        # diagnostics) without dragging in every sibling workflow
        # the way `/api/v1/admin/jobs/:id` does.
        get  "workflows/:id",                   to: "workflows#show"
        post "workflows/:id/retry_step",        to: "workflows#retry_step"
        post "workflows/:id/cleanup_workspace", to: "workflows#cleanup_workspace"

        get "runtime_images", to: "runtime_images#show"
        post "runtime_images/reconcile", to: "runtime_images#reconcile"
        post "macos_worker_releases", to: "macos_worker_releases#create"
        post "macos_worker_releases/activate", to: "macos_worker_releases#activate"
        get "macos_worker_releases/status", to: "macos_worker_releases#status"
        get "coworker_base_releases", to: "coworker_base_releases#index"
        post "coworker_base_releases/rollback", to: "coworker_base_releases#rollback"
        post "coworker_base_releases/:id/promote", to: "coworker_base_releases#promote"
        post "coworker_base_releases/:id/revoke", to: "coworker_base_releases#revoke"
        post "coworker_base_releases/:id/support", to: "coworker_base_releases#support"
        resources :runtime_image_build_network_rules, only: %i[index create update destroy]
        get "runtime_image_build_requests", to: "runtime_image_build_requests#index"
        post "runtime_image_build_requests/:id/cancel", to: "runtime_image_build_requests#cancel"
        get "runtime_image_build_requests/:id/evidence", to: "runtime_image_build_evidences#show"

        # Subprocess inventory for external admin API clients.
        # Index supports ?state=running|finished|all (default
        # "active_or_recent"), ?kind=, ?hostname=, ?since=,
        # ?run_id=, ?workflow_id=. Detail returns the same payload
        # plus host metrics (cpu_percent, rss_bytes) when running.
        # Kill flips kill_requested_at — the owning worker pod
        # polls that flag and terminates the local pid; the response
        # returns the updated row immediately.
        resources :processes, only: %i[ index show ], controller: "spawned_processes" do
          member do
            post :kill
          end
        end
        match "*plugin_route", to: "plugin_routes#show", via: :all, constraints: lambda { |request|
          PluginRouteResolver.declared_api_route?(request, controller_prefix: "api/v1/admin/")
        }
      end

      # Credential-free plugin endpoints must opt into the public controller
      # namespace in their manifest. Keeping the dispatcher generic preserves
      # plugin deletion: core never names a plugin or one of its routes.
      match "*plugin_route", to: "public/plugin_routes#show", via: :all, constraints: lambda { |request|
        PluginRouteResolver.declared_api_route?(request, controller_prefix: "api/v1/public/")
      }
    end
  end
  get ".well-known/apple-app-site-association", to: "apple_app_site_associations#show", format: false

  get "repositories", to: "spa#show", as: :repositories
  get "repositories/new", to: "spa#show", as: :new_repository
  get "repositories/:id/edit", to: "spa#show", as: :edit_repository, constraints: { id: /\d+/ }
  get "repositories/:id", to: "spa#show", as: :repository, constraints: { id: /\d+/ }
  resources :repositories, only: [] do
    # Repository-scoped chat routes were retired — the chat surface is
    # the top-level /chats/:id SPA route, backed by the /api/v1/app/chats
    # endpoints.
    # The repository chat home (no tab, no UI entry point) is gone;
    # the per-repo controller was pure duplication of the top-level chat flow.
    get "documents", to: "spa#show", as: :documents
  end
  get "repositories/:repository_id/skills/new", to: "spa#show", as: :new_repository_skill_job

  get "chats/search", to: "spa#show", as: :search_chats
  get "chats/shared/:token", to: "spa#show", as: :shared_chat
  get "chats/:id", to: "spa#show", as: :chat, constraints: { id: /\d+/ }
  get "s/:slug", to: "slug_redirects#show", as: :slug_ref_redirect, constraints: { slug: /[^\/]+/ }
  get ":slug", to: "slug_redirects#show", constraints: { slug: /[A-Z][A-Z0-9_]*-\d+/ }

  get "notifications", to: "spa#show", as: :notifications
  get "notifications/settings", to: "spa#show", as: :notification_settings
  get "repositories/:repository_id/scheduled_tasks", to: "spa#show", as: :repository_scheduled_tasks
  get "cron_templates/new", to: "spa#show", as: :new_cron_template
  get "cron_templates/:id", to: "spa#show", as: :cron_template, constraints: { id: /\d+/ }
  get "cron_templates/:id/edit", to: "spa#show", as: :edit_cron_template, constraints: { id: /\d+/ }
  # Only `profile_path` still has a named-helper caller (dashboard payloads,
  # job claims, repository summaries) -- the plugin's own `paths` is what
  # makes the React route work, this is only the URL helper. The bare
  # `/profiles` index has no such caller and is covered by the blanket route.
  get "profiles/:id", to: "spa#show", as: :profile, constraints: { id: /\d+/ }
  get "instance", to: "spa#show", as: :instance
  get "achievements", to: "legacy_profile_redirects#show"
  get "onboarding", to: "spa#show", as: :onboarding
  get "app-shell", to: "spa#show", as: :app_shell
  get "dashboard", to: "spa#show", as: :dashboard
  get "dashboard/epics", to: "spa#show", as: :dashboard_epics
  get "dashboard/jobs", to: "spa#show", as: :dashboard_jobs
  get "dashboard/workflows", to: "spa#show", as: :dashboard_workflows
  get "memories", to: "spa#show", as: :memories
  get "workflows", to: redirect(status: 302) { |_params, request|
    query = request.query_parameters.except("subject").to_query
    query.present? ? "/dashboard/workflows?#{query}" : "/dashboard/workflows"
  }

  get "epics", to: redirect(status: 302) { |_params, request|
    query = request.query_parameters.except("subject").to_query
    query.present? ? "/dashboard/epics?#{query}" : "/dashboard/epics"
  }, as: :epics
  get "epics/new", to: "spa#show", as: :new_epic
  get "epics/:id", to: "spa#show", as: :epic, constraints: { id: /[a-zA-Z0-9_-]+/ }
  get "epics/:id/edit", to: "spa#show", as: :edit_epic, constraints: { id: /[a-zA-Z0-9_-]+/ }
  get "tags", to: "spa#show", as: :tags
  get "invitations", to: "spa#show", as: :invitations
  # Legacy compatibility: the account menu's `/settings` entry is the
  # per-user credentials page. App-wide settings live at `/settings/edit`
  # and remain admin-only.
  get "settings", to: "spa#show"
  get "settings/edit", to: "spa#show", as: :edit_settings
  get "profile", to: "spa#show", as: :account_profile
  get "settings/agent", to: "spa#show", as: :agent_settings
  get "settings/preferences", to: "spa#show", as: :account_preferences
  get "jobs/new", to: "spa#show", as: :new_job
  get "jobs/:id/source", to: "spa#show", as: :source_job, constraints: { id: /[a-zA-Z0-9_-]+/ }
  get "jobs/:id", to: "spa#show", as: :job, constraints: { id: /[a-zA-Z0-9_-]+/ }
  get "admin/resource_admission", to: "spa#show", as: :admin_resource_admission
  get "admin/queue", to: "spa#show", as: :admin_queue_root
  get "admin/queue/:tab", to: "spa#show", as: :admin_queue, constraints: { tab: /active|pending|failed|recurring|workers/ }
  get "admin/plugins/:name", to: "spa#show", as: :admin_plugin, constraints: { name: /[^\/]+/ }
  get "admin/processes", to: "spa#show", as: :admin_processes
  get "admin/processes/:id", to: "spa#show", as: :admin_process, constraints: { id: /\d+/ }
  get "admin/users", to: "spa#show", as: :admin_users
  get "admin/maintenance_tasks", to: "spa#show", as: :admin_maintenance_tasks
  get "admin/maintenance_tasks/:id", to: "spa#show", as: :admin_maintenance_task, constraints: { id: /\d+/ }
  get "admin/installations", to: "spa#show", as: :admin_installations
  get "admin/github_app/register", to: "spa#show", as: :admin_github_app_register
  get "admin/github_app/confirm", to: "spa#show", as: :admin_github_app_confirm

  namespace :admin do
    # Raw transcript download for offline analysis.
    get "runs/:run_id/transcript/download", to: "transcripts#download", as: :run_transcript_download

    get "github_app/callback", to: "github_app#callback", as: :github_app_callback
    # Session-free bounce page: re-submits the App manifest as a POST to
    # GitHub from the user's default browser (state token is the credential).
    get "github_app/manifest", to: "github_app#manifest", as: :github_app_manifest
  end

  root "spa#show"

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check
  get "readyz" => "readiness#show", as: :readiness_check

  # Prometheus scrape endpoint. Aggregate, label-bounded metrics only; see
  # docs/engineering/operations/metrics.md.
  get "metrics" => "metrics#show", as: :metrics

  # Render dynamic PWA files from app/views/pwa/* (remember to link manifest in application.html.erb)
  get "manifest.json" => "rails/pwa#manifest", as: :pwa_manifest
  get "apple-touch-icon.png" => "pwa_assets#apple_touch_icon", as: :apple_touch_icon
  get "apple-touch-icon-precomposed.png" => "pwa_assets#apple_touch_icon", as: :apple_touch_icon_precomposed
  get "service-worker.js" => "pwa_assets#service_worker", as: :pwa_service_worker
  get "pwa/unavailable" => "pwa_assets#unavailable", as: :pwa_unavailable

  # SPA shell for every path the React router owns, so a hard reload never
  # 404s just because core (or a plugin) forgot to hand-declare it here --
  # this is how the git_history repo tab, then Mockups and Scheduled Tasks,
  # each shipped unreachable. Declared last so every explicit route above
  # still wins. "/api" is excluded so an unmatched API call keeps returning a
  # JSON 404 instead of an HTML shell. "/rails" is excluded too: Active
  # Storage, Action Mailbox, and other Railtie-owned GET routes live in gem
  # `config/routes.rb` files that Rails loads AFTER this one (see
  # `Rails.application.routes_reloader.paths`), so they land BEHIND this
  # wildcard in the final route set rather than in front of it -- without the
  # exclusion this route would swallow blob downloads and the mailbox health
  # check instead of losing to them "by declaration order". Static file paths
  # are excluded so a missing file is a 404 rather than the HTML shell -- or,
  # signed out, a redirect to the login page -- which a browser loading a
  # module reports only as "'text/html' is not a valid JavaScript MIME type".
  spa_excluded_prefixes = [ "/api", "/mcp/", "/rails", "/assets/", "/excalidraw-assets/", "/plugin-icons/", "/favicon.ico" ].freeze
  get "*path", to: "spa#show", constraints: ->(req) { !req.path.start_with?(*spa_excluded_prefixes) }, format: false
end
