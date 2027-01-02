require "scheduled_tasks/data_cleanup"

module ScheduledTasks
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "scheduled_tasks" do
    provides "data_invariants:rule_pack" => "ScheduledTasks"
    experimental false
    requires_syrus nil
    display_name "Scheduled Tasks"
    description "Recurring and one-shot agent prompts attached to a repository, with no GitHub issue required."
    long_description "Scheduled Tasks fires agent work on a schedule: a cron expression or a one-shot datetime, a prompt, and a repository.\n\nEach fire creates a Job the normal pipeline picks up, so a schedule can survey a repository, refresh docs, or sweep for dead code without anyone filing an issue. \"No changes\" is an explicit happy path -- a survey that finds nothing closes successfully.\n\nIncludes reusable prompt/schedule templates, per-schedule auto-approval, and a pile-up policy for when the previous fire's PR is still open."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/scheduled_tasks.svg"
    author "Thomas Kadauke"
    category "input_source"
    default_enabled true
    # Only for CadenceLlmFallback, the third tier of the cadence parser, which
    # borrows that plugin's Gemini client. It already fails closed for every
    # user without a Gemini API key, so an absent plugin is a case it handles.
    optionally_depends_on [ "video_walkthroughs", "metrics_dashboard", "calendar" ]
    disableable true
    # Due schedules are polled once a minute, the cadence the host's
    # recurring.yml used before this moved.
    tick_interval 1.minute

    lifecycle callback_providers: "ScheduledTasks::Callbacks",
              domain_subscribers: "ScheduledTasks::Subscribers"
    job_origin key: "scheduled_tasks", provider: "ScheduledTasks::JobOrigin"
    provides sidebar_pages: "ScheduledTasks::SidebarPages",
             action_provider: "ScheduledTasks::ScheduleActions",
             navigation_provider: %w[ScheduledTasks::NavigationProvider::Tasks ScheduledTasks::NavigationProvider::Templates],
             repo_page_tabs: "ScheduledTasks::RepoPageTabs",
             repository_recommendation: "ScheduledTasks::Recommendations",
             "metrics_dashboard:tab" => "ScheduledTasks::MetricsDashboardTabs",
             "calendar:event_source" => "ScheduledTasks::CalendarEventSource"
    toolkit chat_tools: "ScheduledTasks::ChatToolSet", permissions: "ScheduledTasks::PermissionProvider"
    workflow_kinds closure_reasons: [
      { reason: "replaced_by_scheduled_task", category: "bookkeeping" }
    ]
    surface filter_chips: { job: { "scheduled_task_id" => "ScheduledTasks::Filters::ScheduledTaskId" } }

    cli_commands [
      {
        path: %w[schedule show], summary: "Show a schedule", handler: "ScheduledTasks::Cli::Show",
        arguments: [ { name: "ID", type: :string, required: true } ]
      },
      {
        path: %w[schedule run], summary: "Run a schedule now", handler: "ScheduledTasks::Cli::Run",
        arguments: [ { name: "ID", type: :string, required: true } ]
      }
    ]

    route :get,    "/api/v1/app/cron_templates", to: "api/v1/app/cron_templates#index"
    route :post,   "/api/v1/app/cron_templates", to: "api/v1/app/cron_templates#create"
    route :post,   "/api/v1/app/cron_templates/preview_schedule", to: "api/v1/app/cron_templates#preview_schedule"
    route :get,    "/api/v1/app/cron_templates/:id", to: "api/v1/app/cron_templates#show"
    route :patch,  "/api/v1/app/cron_templates/:id", to: "api/v1/app/cron_templates#update"
    route :delete, "/api/v1/app/cron_templates/:id", to: "api/v1/app/cron_templates#destroy"

    route :get,    "/api/v1/app/repositories/:repository_id/scheduled_tasks/new", to: "api/v1/app/scheduled_tasks#new"
    route :get,    "/api/v1/app/repositories/:repository_id/scheduled_tasks", to: "api/v1/app/scheduled_tasks#repository_index"
    route :post,   "/api/v1/app/repositories/:repository_id/scheduled_tasks", to: "api/v1/app/scheduled_tasks#create"
    route :patch,  "/api/v1/app/repositories/:repository_id/scheduled_tasks/:id", to: "api/v1/app/scheduled_tasks#repository_update"
    route :delete, "/api/v1/app/repositories/:repository_id/scheduled_tasks/:id", to: "api/v1/app/scheduled_tasks#repository_destroy"
    route :post, "/api/v1/app/scheduled_tasks/actions", to: "api/v1/app/schedule_actions#create"
    route :get,    "/api/v1/app/scheduled_tasks/new", to: "api/v1/app/scheduled_tasks#new_repository_options"
    route :get,    "/api/v1/app/scheduled_tasks", to: "api/v1/app/scheduled_tasks#index"
    route :post,   "/api/v1/app/scheduled_tasks/preview_schedule", to: "api/v1/app/scheduled_tasks#preview_schedule"
    route :get,    "/api/v1/app/scheduled_tasks/:id", to: "api/v1/app/scheduled_tasks#show"
    route :patch,  "/api/v1/app/scheduled_tasks/:id", to: "api/v1/app/scheduled_tasks#update"
    route :delete, "/api/v1/app/scheduled_tasks/:id", to: "api/v1/app/scheduled_tasks#destroy"
    route :post,   "/api/v1/app/scheduled_tasks/:id/pause", to: "api/v1/app/scheduled_tasks#pause"
    route :post,   "/api/v1/app/scheduled_tasks/:id/resume", to: "api/v1/app/scheduled_tasks#resume"
    route :post,   "/api/v1/app/scheduled_tasks/:id/fire_now", to: "api/v1/app/scheduled_tasks#fire_now"

    # Bearer-token admin API — instance-wide inspection/pause/unpause/fire,
    # for operators without a browser session (see CLAUDE.md's admin API
    # guidance). Authoring stays app-API/SPA-only.
    route :get,    "/api/v1/admin/scheduled_tasks", to: "api/v1/admin/scheduled_tasks#index"
    route :get,    "/api/v1/admin/scheduled_tasks/:id", to: "api/v1/admin/scheduled_tasks#show"
    route :post,   "/api/v1/admin/scheduled_tasks/:id/pause", to: "api/v1/admin/scheduled_tasks#pause"
    route :post,   "/api/v1/admin/scheduled_tasks/:id/unpause", to: "api/v1/admin/scheduled_tasks#unpause"
    route :post,   "/api/v1/admin/scheduled_tasks/:id/fire", to: "api/v1/admin/scheduled_tasks#fire"
    route :get,    "/api/v1/admin/cron_templates", to: "api/v1/admin/cron_templates#index"
    route :get,    "/api/v1/admin/cron_templates/:id", to: "api/v1/admin/cron_templates#show"

    # A plain aggregate value on a timer -- the declarative sample-block form
    # (see Syrus::Host::PluginApi::Definition#metrics) samples this on the shared
    # control-plane tick, independent of Callbacks#on_tick's own poll cadence.
    metrics do
      gauge :autopaused_total,
            comment: "Tasks currently auto-paused after hitting AppSetting.max_job_failures" do
        Task.alive.where(state: "auto_paused").count
      end
    end

    frontend routes: { "scheduled_tasks/ScheduledTasksPage" => "app/frontend/routes/ScheduledTasksPage.tsx" },
             i18n: [ "app/frontend/i18n/locales/*/scheduled_tasks.json" ]

    # Schedules only fire while the plugin is on; the rows outlive it being
    # disabled, so cleanup is installed with `always`.
    always do |scope|
      ScheduledTasks::DataCleanup.install_into(scope)
    end
  end
end
