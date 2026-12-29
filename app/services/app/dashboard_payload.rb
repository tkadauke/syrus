module App
  class DashboardPayload
    include Rails.application.routes.url_helpers
    include OwnershipScoping
    include KanbanLanes
    include LandingQueue
    include RecordSerializers
    include ChromeSerializers

    SUBJECTS = %w[job epic workflow].freeze
    VIEWS = %w[list kanban].freeze
    # Ownership-scope constants shared across the OwnershipScoping and
    # ChromeSerializers concerns; kept on the class body so both resolve them
    # via Module.nesting (a constant in one concern is invisible to another).
    OWNERSHIP_SCOPES = %w[mine team claimable user].freeze
    DEFAULT_OWNERSHIP_SCOPE = "mine"
    TEAM_FOCUSED_SUBJECTS = %w[epic job workflow].freeze
    SECTIONS = %w[full chrome controls rows].freeze
    DEFAULT_SUBJECT = "epic"
    DEFAULT_VIEW = "list"
    FILTER_CLASSES = { "job" => Jobs::Filter, "epic" => Epics::Filter, "workflow" => Workflows::Filter }.freeze
    FOLDER_PREFERENCE_DEFAULTS = {
      [ "epic", "null" ] => { "view" => "kanban" },
      [ "epic", "epics_mine" ] => { "view" => "kanban" },
      [ "epic", "epics_claimable" ] => { "view" => "list" },
      [ "job", "landing_queue" ] => { "sort_column" => "landing_queue_position", "sort_direction" => "asc" }
    }.freeze
    PER_PAGE = 25
    KANBAN_LIMIT_OPTIONS = [ 10, 25, 50, 100 ].freeze
    KANBAN_PER_PAGE = 25
    STABLE_CHROME_CACHE_VERSION = 1
    JOB_KANBAN_LANES = %w[backlog blocked queued running succeeded landing failed].freeze
    WORKFLOW_DONE_STATES = %w[succeeded failed cancelled blocked].freeze
    class InvalidScope < StandardError; end

    def self.call(user:, params:, accessible_jobs_scope: nil)
      new(user: user, params: params, accessible_jobs_scope: accessible_jobs_scope).call
    end

    def initialize(user:, params:, accessible_jobs_scope: nil)
      @user = user
      @params = params
      @accessible_jobs_scope = accessible_jobs_scope || Job.visible_to(user)
    end

    def call
      PerformanceLogging.phase("dashboard_payload", subject: subject, view: view, ownership_scope: ownership_scope) do
        SmartFolder.ensure_builtins_for_subject!(subject)

        case section
        when "chrome"
          PerformanceLogging.phase("dashboard_payload.chrome", subject: subject, view: view, ownership_scope: ownership_scope) { chrome_payload }
        when "rows"
          PerformanceLogging.phase("dashboard_payload.rows", subject: subject, view: view, ownership_scope: ownership_scope) { rows_payload }
        when "controls"
          PerformanceLogging.phase("dashboard_payload.controls", subject: subject, view: view, ownership_scope: ownership_scope) { controls_payload }
        else
          chrome = PerformanceLogging.phase("dashboard_payload.chrome", subject: subject, view: view, ownership_scope: ownership_scope) { chrome_payload }
          rows = PerformanceLogging.phase("dashboard_payload.rows", subject: subject, view: view, ownership_scope: ownership_scope) { rows_payload }
          merge_chrome_and_rows_payload(chrome, rows, controls_payload)
        end
      end
    end

    def chrome_payload
      stable = stable_chrome_payload
      ui_panels = (stable.fetch(:ui_panels) + volatile_ui_panels_json).sort_by { |panel| panel[:order].to_i }

      volatile_chrome_payload
        .merge(stable)
        .merge(ui_panels: ui_panels, banner_panels: banner_panels_json)
    end

    def volatile_chrome_payload
      {
        subject: subject,
        view: view,
        page: page,
        per_page: PER_PAGE,
        counts: PerformanceLogging.phase("dashboard_chrome.counts", subject: subject) { counts },
        ownership_scope: PerformanceLogging.phase("dashboard_chrome.ownership_scope", subject: subject) { ownership_scope_json },
        ownership: PerformanceLogging.phase("dashboard_chrome.ownership", subject: subject) { ownership_json },
        filter: smart_folder_resolution.filter.to_h,
        landing_queue: PerformanceLogging.phase("dashboard_chrome.landing_queue", subject: subject) { landing_queue_json },
        provider_availability: PerformanceLogging.phase("dashboard_chrome.provider_availability", subject: subject) { provider_availability_by_provider },
        smart_folders: PerformanceLogging.phase("dashboard_chrome.smart_folders", subject: subject) { smart_folders_json },
        active_smart_folder_id: smart_folder_resolution.active_smart_folder_id,
        active_smart_folder_filter: active_smart_folder&.filter,
        setup: PerformanceLogging.phase("dashboard_chrome.setup", subject: subject) { ::App::SetupStatus.call(user: user) }
      }
    end

    def stable_chrome_payload
      PerformanceLogging.phase("dashboard_chrome.stable", subject: subject) do
        Rails.cache.fetch(stable_chrome_cache_key, expires_in: 1.hour) do
          PerformanceLogging.phase("dashboard_chrome.stable.build", subject: subject) do
            build_stable_chrome_payload
          end
        end
      end
    end

    def build_stable_chrome_payload
      {
        preferences: PerformanceLogging.phase("dashboard_chrome.preferences", subject: subject) { preferences_json },
        ui_panels: PerformanceLogging.phase("dashboard_chrome.ui_panels", subject: subject) { ui_panels_json },
        paths: PerformanceLogging.phase("dashboard_chrome.paths", subject: subject) { paths_json }
      }
    end

    def controls_payload
      { subject: subject, controls: PerformanceLogging.phase("dashboard_controls", subject: subject) { controls_json } }
    end

    def rows_payload
      lanes = PerformanceLogging.phase("dashboard_rows.lanes", subject: subject, view: view) { lanes_json }
      result = if view == "kanban"
        { total: lanes.sum { |lane| lane.fetch(:total_count) }, items: [] }
      else
        PerformanceLogging.phase("dashboard_rows.current_result", subject: subject, view: view, ownership_scope: ownership_scope) { current_result }
      end
      {
        subject: subject,
        view: view,
        page: page,
        per_page: PER_PAGE,
        total: result.fetch(:total),
        total_pages: total_pages(result.fetch(:total)),
        total_estimated: result.fetch(:total_estimated, false),
        items: result.fetch(:items),
        lanes: lanes,
        kanban_limit: view == "kanban" ? kanban_limit : nil
      }
    end

    def section
      @section ||= params[:section].to_s.presence_in(SECTIONS) || "full"
    end

    private

    attr_reader :user, :params, :accessible_jobs_scope

    # Stable chrome can vary with preferences, saved folders, permission grants,
    # repository/plugin configuration, and the selected folder's plugin context.
    # Folding each source revision into the key gives those mutations explicit,
    # targeted invalidation without flushing unrelated users' dashboard caches.
    def stable_chrome_cache_key
      [
        "dashboard_chrome_stable",
        STABLE_CHROME_CACHE_VERSION,
        ENV.fetch("GIT_SHA", "dev"),
        user.id,
        ::App::DashboardChromeCache.revision_for(user),
        subject,
        view,
        ownership_scope,
        selected_owner_user&.id,
        active_smart_folder&.id
      ]
    end

    def provider_availability_by_provider
      @provider_availability_by_provider ||= PerformanceLogging.phase("dashboard_provider_availability.all_for_user") do
        ::App::ProviderAvailability.all_for_user(user)
      end
    end

    def provider_availability_for(provider)
      provider_availability_by_provider[provider]
    end

    def current_result
      @current_result ||= case subject
      when "job"
        jobs_result
      when "workflow"
        workflows_result
      else
        epics_result
      end
    end

    def current_filter
      smart_folder_resolution.filter
    end

    def subject
      @subject ||= normalize_subject(params[:subject]) ||
                   normalize_subject(params[:dashboard_subject]) ||
                   normalize_subject(user.dashboard_preferences["last_subject"]) ||
                   DEFAULT_SUBJECT
    end

    def view
      @view ||= params[:view].to_s.presence_in(available_views) ||
                folder_pref_view ||
                user.dashboard_preferences.dig(subject.pluralize, "last_view").to_s.presence_in(available_views) ||
                user.dashboard_preferences["last_view"].to_s.presence_in(available_views) ||
                DEFAULT_VIEW
    end

    def available_views
      subject == "workflow" ? VIEWS : VIEWS + %w[dependencies]
    end

    def folder_pref_view
      slot = active_folder_preference_slot
      return slot["view"].to_s.presence_in(available_views) if slot.key?("view")

      folder_preference_default("view").to_s.presence_in(available_views)
    end

    def page
      @page ||= [ Integer(params[:page], exception: false).to_i, 1 ].max
    end

    def active_repo_ids
      @active_repo_ids ||= active_repositories_scope.pluck(:id)
    end

    def active_repositories_scope
      @active_repositories_scope ||= Repository.active.where(id: accessible_repository_ids)
    end

    def accessible_repository_ids
      @accessible_repository_ids ||= begin
        member_repo_ids = Repository.accessible_repository_ids_for(user)
        upstream_repo_ids = Repository.where(id: member_repo_ids).where.not(upstream_repository_id: nil).select(:upstream_repository_id)

        Repository.where(id: member_repo_ids).or(Repository.where(id: upstream_repo_ids)).select(:id)
      end
    end

    def ui_panels_json
      @ui_panels_json ||= core_ui_panels_json + ::App::UiSlotsPayload.panels_for(
        slot: "dashboard.jobs.notice",
        context: ui_panel_context,
        cacheable: true
      )
    end

    # Full-width banners above the dashboard body (for example a plugin's
    # operational alert). Always rebuilt: banners describe live state.
    def banner_panels_json
      PerformanceLogging.phase("dashboard_chrome.banner_panels", subject: subject) do
        ::App::UiSlotsPayload.panels_for(slot: "dashboard.banner", context: ui_panel_context, cacheable: false)
      end
    end

    def volatile_ui_panels_json
      PerformanceLogging.phase("dashboard_chrome.ui_panels.volatile", subject: subject) do
        ::App::UiSlotsPayload.panels_for(
          slot: "dashboard.jobs.notice",
          context: ui_panel_context,
          cacheable: false
        )
      end
    end

    def ui_panel_context
      {
        user: user,
        subject: subject,
        view: view,
        active_smart_folder: active_smart_folder,
        active_repositories_scope: active_repositories_scope,
        accessible_jobs_scope: accessible_jobs_scope
      }
    end

    def core_ui_panels_json
      []
    end

    def jobs_base_scope
      @jobs_base_scope ||= apply_ownership_scope(
        Job.visible_to(user, scope: Job.where(repository_id: active_repo_ids)),
        :job
      )
    end

    def epics_base_scope
      @epics_base_scope ||= apply_ownership_scope(Epic.where(repository_id: active_repo_ids), :epic)
    end

    def workflows_base_scope
      @workflows_base_scope ||= apply_ownership_scope(
        Workflow.joins(:job).merge(
          Job.visible_to(user, scope: Job.where(repository_id: active_repo_ids))
        ),
        :workflow
      )
    end

    def active_smart_folder
      @active_smart_folder ||= begin
        id = Integer(params[:smart_folder_id], exception: false)
        if id.nil? && !param_key?(:smart_folder_id)
          id = Integer(user.dashboard_preferences.dig(subject.pluralize, "last_smart_folder_id"), exception: false)
        end

        if id
          SmartFolder.for_subject(subject)
                     .where("user_id IS NULL OR user_id = ?", user.id)
                     .find_by(id: id)
        elsif default_inbox_smart_folder?
          default_inbox_smart_folder
        end
      end
    end

    # `active_smart_folder` and `active_folder_key_for_prefs` both fall
    # back to the default inbox folder independently; memoize the lookup
    # so a single request issues one SmartFolder builtins query instead
    # of two.
    def default_inbox_smart_folder
      return @default_inbox_smart_folder if defined?(@default_inbox_smart_folder)

      @default_inbox_smart_folder = SmartFolder.find_builtin_by_attention("inbox")
    end

    def active_folder_key_for_prefs
      @active_folder_key_for_prefs ||= begin
        id = Integer(params[:smart_folder_id], exception: false)
        unless id || param_key?(:smart_folder_id)
          id = Integer(user.dashboard_preferences.dig(subject.pluralize, "last_smart_folder_id"), exception: false)
        end

        if id.nil? && default_inbox_smart_folder?
          id = default_inbox_smart_folder&.id
        end

        id&.to_s || "null"
      end
    end

    def active_folder_builtin_key
      @active_folder_builtin_key ||= begin
        id_str = active_folder_key_for_prefs
        return "null" if id_str == "null"

        folder = SmartFolder.for_subject(subject).where(user_id: nil).builtin.find_by(id: id_str.to_i)
        return "null" unless folder

        definition = SmartFolder::BUILTINS_BY_SUBJECT.fetch(subject, []).find do |candidate|
          candidate.fetch(:name) == folder.name
        end
        definition&.fetch(:key) || "null"
      end
    end

    def active_folder_preference_slot
      user.dashboard_preferences.dig(subject.pluralize, "folder_prefs", active_folder_key_for_prefs) || {}
    end

    def folder_preference_default(key)
      FOLDER_PREFERENCE_DEFAULTS.dig([ subject, active_folder_builtin_key ], key)
    end

    def dashboard_sort(subject_name = subject)
      normalized_subject = subject_name.to_s.delete_suffix("s")
      subject_preferences = user.dashboard_preferences.fetch(normalized_subject.pluralize)
      slot = normalized_subject == subject ? active_folder_preference_slot : {}

      column = params[:sort_column].to_s.presence_in(User::DASHBOARD_SORT_COLUMNS.fetch(normalized_subject)) ||
               slot["sort_column"].to_s.presence_in(User::DASHBOARD_SORT_COLUMNS.fetch(normalized_subject)) ||
               folder_sort_default(normalized_subject, "sort_column").to_s.presence_in(User::DASHBOARD_SORT_COLUMNS.fetch(normalized_subject)) ||
               subject_preferences["sort_column"].to_s.presence_in(User::DASHBOARD_SORT_COLUMNS.fetch(normalized_subject)) ||
               User::DASHBOARD_SORT_DEFAULTS.fetch(normalized_subject).fetch("column")
      direction = params[:sort_direction].to_s.presence_in(User::DASHBOARD_SORT_DIRECTIONS) ||
                  slot["sort_direction"].to_s.presence_in(User::DASHBOARD_SORT_DIRECTIONS) ||
                  folder_sort_default(normalized_subject, "sort_direction").to_s.presence_in(User::DASHBOARD_SORT_DIRECTIONS) ||
                  subject_preferences["sort_direction"].to_s.presence_in(User::DASHBOARD_SORT_DIRECTIONS) ||
                  User::DASHBOARD_SORT_DEFAULTS.fetch(normalized_subject).fetch("direction")

      return { column: column, direction: direction } if normalized_subject == "job"

      { "column" => column, "direction" => direction }
    end

    def folder_sort_default(subject_name, key)
      return unless subject_name == subject

      folder_preference_default(key)
    end

    def default_inbox_smart_folder?
      subject == "job" &&
        params[:view] == "list" &&
        !param_key?(:smart_folder_id) &&
        !filter_param_present?
    end

    def filter_param_present?
      params[Filters::QueryParam::PARAM_NAME].present? ||
        Jobs::Filter::LEGACY_URL_KEYS.any? { |key| params[key].present? }
    end

    def param_key?(key)
      params.key?(key) || params.key?(key.to_s)
    end

    def jobs_result
      PerformanceLogging.phase("dashboard_jobs_result", view: view, ownership_scope: ownership_scope) do
        PerformanceLogging.phase("dashboard_jobs.landing_queue_snapshot", view: view) { ensure_landing_queue_snapshot! if landing_queue_visible? }
        scope = filtered_jobs_scope
        rows_only_estimate = rows_only_job_result?
        total = PerformanceLogging.phase("dashboard_jobs.total", exact: !rows_only_estimate) do
          rows_only_estimate ? nil : scope.count
        end
        scope = scope.preload(
          :repository,
          :user,
          :owner_user,
          :proposer,
          :claimed_by_user,
          :tags,
          :pr_links,
          :deployment_stage_statuses,
          { dependencies: [ :depends_on_epic, { depends_on_job: :deployment_stage_statuses } ] },
          { chat_proposals: [ :chat_session, :message_anchors ] },
          { epic: { chat_proposals: [ :chat_session, :message_anchors ] } }
        )
        jobs = PerformanceLogging.phase("dashboard_jobs.query", page: page, view: view, rows_only_estimate: rows_only_estimate) do
          sorted_jobs(scope, limit_extra: rows_only_estimate).to_a
        end
        if rows_only_estimate
          total = estimated_total_from_page!(jobs)
        end
        @current_jobs = jobs
        PerformanceLogging.phase("dashboard_jobs.preload_runtime_state", count: jobs.size, view: view) { preload_job_runtime_state(jobs) }
        preload_epic_job_counts(jobs)
        items = PerformanceLogging.phase("dashboard_jobs.serialize", count: jobs.size, view: view) { jobs.map { |job| job_json(job) } }

        { total: total, total_estimated: rows_only_estimate, items: items }
      end
    end

    def epics_result
      PerformanceLogging.phase("dashboard_epics_result", view: view, ownership_scope: ownership_scope) do
        scope = filtered_epics_scope.includes(
          :owner,
          :repository,
          :owner_user,
          dependencies: [ :depends_on_epic, { depends_on_job: :deployment_stage_statuses }, :unresolved_chat_proposal ]
        ).preload(:proposer)
        total = PerformanceLogging.phase("dashboard_epics.total") { scope.count }
        epics = PerformanceLogging.phase("dashboard_epics.query", page: page, view: view) { paginate(apply_sort(scope, :epic)).to_a }
        PerformanceLogging.phase("dashboard_epics.preload_job_stats", count: epics.size) { preload_epic_dashboard_job_stats(epics) }
        items = PerformanceLogging.phase("dashboard_epics.serialize", count: epics.size, view: view) { epics.map { |epic| epic_json(epic) } }

        { total: total, items: items }
      end
    end

    def workflows_result
      PerformanceLogging.phase("dashboard_workflows_result", view: view, ownership_scope: ownership_scope) do
        scope = filtered_workflows_scope.includes(job: [ :repository, :user, :owner_user ]).preload(job: :proposer)
        total = PerformanceLogging.phase("dashboard_workflows.total") { scope.count }
        workflows = PerformanceLogging.phase("dashboard_workflows.query", page: page, view: view) { paginate(apply_sort(scope, :workflow)).to_a }
        PerformanceLogging.phase("dashboard_workflows.preload_step_counts", count: workflows.size) { preload_workflow_step_counts(workflows) }
        items = PerformanceLogging.phase("dashboard_workflows.serialize", count: workflows.size, view: view) { workflows.map { |workflow| workflow_json(workflow) } }

        { total: total, items: items }
      end
    end

    def jobs_filter
      smart_folder_resolution.filter
    end

    def filtered_jobs_scope
      @filtered_jobs_scope ||= jobs_filter.apply(jobs_base_scope)
    end

    def epics_filter
      smart_folder_resolution.filter
    end

    def filtered_epics_scope
      @filtered_epics_scope ||= begin
        scope = epics_base_scope
        scope = scope.where.not(state: Epic::ARCHIVED_STATE) unless epics_filter.includes_archived_state?
        epics_filter.apply(scope)
      end
    end

    def workflows_filter
      smart_folder_resolution.filter
    end

    def smart_folder_resolution
      @smart_folder_resolution ||= Filters::SmartFolderResolution.call(
        filter_class: dashboard_filter_class,
        subject: subject,
        params: params,
        active_smart_folder: active_smart_folder,
        user: user
      )
    end

    def dashboard_filter_class
      FILTER_CLASSES.fetch(subject)
    end

    def filtered_workflows_scope
      @filtered_workflows_scope ||= begin
        scope = workflows_base_scope
        workflows_filter.apply(scope)
      end
    end

    # Subject totals share the smart-folder count revisions (all three
    # subjects) and their coarse TTL bucket; see App::DashboardChromeCache.
    def counts
      @counts ||= PerformanceLogging.phase("dashboard_counts") do
        Rails.cache.fetch(subject_totals_cache_key, expires_in: ::App::DashboardChromeCache::COUNTS_EXPIRES_IN) do
          {
            jobs: PerformanceLogging.phase("dashboard_counts.jobs") { jobs_base_scope.count },
            epics: PerformanceLogging.phase("dashboard_counts.epics") { epics_base_scope.where.not(state: Epic::ARCHIVED_STATE).count },
            workflows: PerformanceLogging.phase("dashboard_counts.workflows") { workflows_base_scope.count }
          }
        end
      end
    end

    def subject_totals_cache_key
      [
        "dashboard_subject_totals",
        user.id,
        subject,
        ownership_scope,
        selected_owner_user&.id,
        active_repo_ids,
        ::App::DashboardChromeCache.count_revision_for(user: user, repository_ids: active_repo_ids, subject: SUBJECTS)
      ]
    end

    def merge_chrome_and_rows_payload(chrome, rows, controls_payload)
      chrome.merge(rows).merge(
        controls: controls_payload.fetch(:controls),
        smart_folders: chrome[:smart_folders]
      )
    end

    def apply_sort(scope, subject_name)
      sort = dashboard_sort(subject_name)
      column = sort_value(sort, "column")
      direction = sort_value(sort, "direction") == "asc" ? :asc : :desc

      case [ subject_name.to_s, column ]
      when [ "job", "title" ]
        scope.reorder(Job.arel_table[:issue_title].public_send(direction), Job.arel_table[:id].public_send(direction))
      when [ "job", "state" ]
        scope.reorder(Job.arel_table[:state].public_send(direction), Job.arel_table[:id].public_send(direction))
      when [ "job", "repository" ]
        scope.joins(:repository).reorder(Repository.arel_table[:name].public_send(direction), Job.arel_table[:id].public_send(direction))
      when [ "job", "landing_queue_position" ]
        scope.reorder(Arel.sql("COALESCE(jobs.approved_at, jobs.updated_at) #{direction.to_s.upcase}"), Job.arel_table[:id].public_send(direction))
      when [ "job", "started_at" ]
        scope.reorder(Job.arel_table[:started_at].public_send(direction), Job.arel_table[:id].public_send(direction))
      when [ "job", "updated_at" ], [ "job", "created_at" ], [ "job", "finished_at" ], [ "job", "approved_at" ],
           [ "job", "claimed_at" ], [ "job", "pr_number" ], [ "job", "issue_number" ], [ "job", "workflows_count" ],
           [ "job", "kind" ], [ "job", "job_type" ], [ "job", "agent_provider" ], [ "job", "closure_reason" ],
           [ "job", "triaging_reason" ], [ "job", "validity" ], [ "job", "branch_name" ], [ "job", "needs_attention_reason" ]
        job_sort(scope, column, direction)
      when [ "job", "claimed_by" ]
        scope.reorder(Job.arel_table[:claimed_by_user_id].public_send(direction), Job.arel_table[:id].public_send(direction))
      when [ "job", "manual_pause_state" ]
        scope.reorder(Job.arel_table[:manual_paused_at].public_send(direction), Job.arel_table[:id].public_send(direction))
      when [ "job", "priority" ]
        scope.reorder(
          Arel.sql("CASE jobs.priority WHEN 'urgent' THEN 0 WHEN 'high' THEN 1 WHEN 'medium' THEN 2 WHEN 'low' THEN 3 ELSE 4 END #{direction.to_s.upcase}"),
          Job.arel_table[:id].public_send(direction)
        )
      when [ "job", "commits_behind_base" ]
        scope.reorder(
          Arel.sql("CASE WHEN jobs.commits_behind_base IS NULL THEN 1 ELSE 0 END ASC"),
          Job.arel_table[:commits_behind_base].public_send(direction),
          Job.arel_table[:id].public_send(direction)
        )
      when [ "epic", "title" ]
        scope.reorder(Epic.arel_table[:title].public_send(direction), Epic.arel_table[:id].public_send(direction))
      when [ "epic", "state" ]
        scope.reorder(Epic.arel_table[:state].public_send(direction), Epic.arel_table[:id].public_send(direction))
      when [ "epic", "repository" ]
        scope.joins(:repository).reorder(Repository.arel_table[:name].public_send(direction), Epic.arel_table[:id].public_send(direction))
      when [ "epic", "number" ], [ "epic", "updated_at" ], [ "epic", "auto_approve_mode" ]
        scope.reorder(Epic.arel_table[column].public_send(direction), Epic.arel_table[:id].public_send(direction))
      when [ "epic", "child_job_count" ], [ "epic", "open_child_count" ], [ "epic", "blocked_child_count" ],
           [ "epic", "child_progress_percent" ], [ "epic", "dependency_count" ]
        epic_metric_sort(scope, column, direction)
      when [ "workflow", "title" ]
        scope.reorder(Workflow.arel_table[:id].public_send(direction))
      when [ "workflow", "state" ]
        scope.reorder(Workflow.arel_table[:state].public_send(direction), Workflow.arel_table[:id].public_send(direction))
      when [ "workflow", "finished_at" ]
        scope.reorder(Workflow.arel_table[:finished_at].public_send(direction), Workflow.arel_table[:id].public_send(direction))
      when [ "workflow", "trigger_kind" ], [ "workflow", "agent_provider" ], [ "workflow", "failure_reason" ],
           [ "workflow", "created_at" ], [ "workflow", "updated_at" ], [ "workflow", "started_at" ]
        scope.reorder(Workflow.arel_table[column].public_send(direction), Workflow.arel_table[:id].public_send(direction))
      else
        default_sort(scope, subject_name, direction)
      end
    end

    def job_sort(scope, column, direction)
      sort_column = column == "job_type" ? "kind" : column
      return scope.reorder(Arel.sql("#{workflow_count_sql} #{direction.to_s.upcase}"), Job.arel_table[:id].public_send(direction)) if sort_column == "workflows_count"

      scope.reorder(Job.arel_table[sort_column].public_send(direction), Job.arel_table[:id].public_send(direction))
    end

    def epic_metric_sort(scope, column, direction)
      sql = case column
      when "child_job_count"
        "(SELECT COUNT(*) FROM jobs WHERE jobs.epic_id = epics.id)"
      when "open_child_count"
        "(SELECT COUNT(*) FROM jobs WHERE jobs.epic_id = epics.id AND jobs.state != 'closed')"
      when "blocked_child_count"
        epic_blocked_child_count_sql
      when "child_progress_percent"
        epic_child_progress_percent_sql
      else
        "(SELECT COUNT(*) FROM epic_dependencies WHERE epic_dependencies.epic_id = epics.id)"
      end

      scope.reorder(Arel.sql("#{sql} #{direction.to_s.upcase}"), Epic.arel_table[:id].public_send(direction))
    end

    def workflow_count_sql
      "(SELECT COUNT(*) FROM workflows WHERE workflows.job_id = jobs.id)"
    end

    def epic_child_progress_percent_sql
      <<~SQL.squish
        (
          SELECT CASE
            WHEN COUNT(*) = 0 THEN 0
            ELSE (100.0 * SUM(CASE WHEN jobs.closure_reason IN ('pr_merged', 'external_pr_merged') THEN 1 ELSE 0 END) / COUNT(*))
          END
          FROM jobs
          WHERE jobs.epic_id = epics.id
        )
      SQL
    end

    def epic_blocked_child_count_sql
      <<~SQL.squish
        (
          SELECT COUNT(DISTINCT child_jobs.id)
          FROM jobs child_jobs
          WHERE child_jobs.epic_id = epics.id
            AND (
              #{epic_release_blocking_sql}
              OR (
                child_jobs.dependencies_overridden_at IS NULL
                AND #{job_dependency_blocking_exists_sql("child_jobs")}
              )
            )
        )
      SQL
    end

    def epic_release_blocking_sql
      <<~SQL.squish
        NOT (
          epics.state IN ('in_progress', 'done')
          AND NOT #{epic_dependency_blocking_exists_sql("epics")}
        )
      SQL
    end

    def epic_dependency_blocking_exists_sql(epic_table)
      <<~SQL.squish
        EXISTS (
          SELECT 1
          FROM epic_dependencies release_dependencies
          LEFT JOIN jobs release_dependency_jobs ON release_dependency_jobs.id = release_dependencies.depends_on_job_id
          LEFT JOIN epics release_dependency_epics ON release_dependency_epics.id = release_dependencies.depends_on_epic_id
          WHERE release_dependencies.epic_id = #{epic_table}.id
            AND (
              (
                release_dependencies.depends_on_job_id IS NULL
                AND release_dependencies.depends_on_epic_id IS NULL
              )
              OR (
                release_dependencies.depends_on_job_id IS NOT NULL
                AND NOT #{job_success_sql("release_dependency_jobs")}
              )
              OR (
                release_dependencies.depends_on_epic_id IS NOT NULL
                AND (
                  release_dependency_epics.id IS NULL
                  OR release_dependency_epics.state != 'done'
                )
              )
            )
        )
      SQL
    end

    def job_dependency_blocking_exists_sql(job_table)
      <<~SQL.squish
        EXISTS (
          SELECT 1
          FROM job_dependencies child_dependencies
          LEFT JOIN jobs dependency_jobs ON dependency_jobs.id = child_dependencies.depends_on_job_id
          LEFT JOIN epics dependency_epics ON dependency_epics.id = child_dependencies.depends_on_epic_id
          WHERE child_dependencies.job_id = #{job_table}.id
            AND (
              (
                child_dependencies.depends_on_job_id IS NULL
                AND child_dependencies.depends_on_epic_id IS NULL
                AND NOT #{pending_job_dependency_succeeded_sql(job_table, "child_dependencies")}
              )
              OR (
                child_dependencies.depends_on_job_id IS NOT NULL
                AND NOT #{job_dependency_succeeded_sql(job_table, "child_dependencies", "dependency_jobs")}
              )
              OR (
                child_dependencies.depends_on_epic_id IS NOT NULL
                AND (
                  dependency_epics.id IS NULL
                  OR dependency_epics.state != 'done'
                )
              )
            )
        )
      SQL
    end

    def job_dependency_succeeded_sql(job_table, dependency_table, dependency_job_table)
      landed_closure_reasons = JobDependency::SatisfactionModes::Landed::LANDED_CLOSURE_REASONS
        .map { |reason| ActiveRecord::Base.connection.quote(reason) }
        .join(", ")

      <<~SQL.squish
        (
          (
            #{dependency_table}.satisfaction_mode = 'closed'
            AND #{dependency_job_table}.state = 'closed'
          )
          OR (
            #{dependency_table}.satisfaction_mode = 'landed'
            AND #{dependency_job_table}.state = 'closed'
            AND (
              (#{dependency_job_table}.closure_reason = 'not_needed')
              OR (
                #{dependency_job_table}.landed_sha IS NOT NULL
                AND #{dependency_job_table}.closure_reason IN (#{landed_closure_reasons})
              )
            )
          )
          OR (
            #{dependency_table}.satisfaction_mode = 'deployment_stage'
            AND EXISTS (
              SELECT 1
              FROM job_deployment_stage_statuses dependency_stage_statuses
              WHERE dependency_stage_statuses.job_id = #{dependency_job_table}.id
                AND dependency_stage_statuses.stage_name = #{dependency_table}.required_deployment_stage_name
            )
          )
          OR (
            #{dependency_table}.satisfaction_mode = 'success'
            AND (
              #{job_success_sql(dependency_job_table)}
              OR (
                #{job_table}.epic_id IS NOT NULL
                AND #{dependency_job_table}.epic_id = #{job_table}.epic_id
                AND #{dependency_job_table}.state IN ('approved', 'landing')
              )
            )
          )
        )
      SQL
    end

    def pending_job_dependency_succeeded_sql(job_table, dependency_table)
      github_issue_url_sql = if ActiveRecord::Base.connection.adapter_name.downcase.include?("mysql")
                               "CONCAT('https://github.com/', #{dependency_table}.unresolved_owner, '/', #{dependency_table}.unresolved_repo, '/issues/', #{dependency_table}.unresolved_number)"
      else
                               "('https://github.com/' || #{dependency_table}.unresolved_owner || '/' || #{dependency_table}.unresolved_repo || '/issues/' || #{dependency_table}.unresolved_number)"
      end

      <<~SQL.squish
        EXISTS (
          SELECT 1
          FROM repositories referenced_repositories
          INNER JOIN epics referenced_epics ON referenced_epics.repository_id = referenced_repositories.id
          WHERE referenced_repositories.user_id = #{job_table}.user_id
            AND referenced_repositories.owner = #{dependency_table}.unresolved_owner
            AND referenced_repositories.name = #{dependency_table}.unresolved_repo
            AND referenced_epics.github_issue_url = #{github_issue_url_sql}
            AND referenced_epics.state = 'done'
        )
      SQL
    end

    def job_success_sql(table_name)
      sanitized_success_reasons = Job::SUCCESSFUL_CLOSURE_REASONS.map { |reason| ActiveRecord::Base.connection.quote(reason) }.join(", ")
      "(#{table_name}.state = 'closed' AND #{table_name}.closure_reason IN (#{sanitized_success_reasons}))"
    end

    def sorted_jobs(scope, limit_extra: false)
      return landing_queue_sorted_jobs(scope) if landing_queue_position_sort?

      paginate(apply_sort(scope, :job), limit_extra: limit_extra)
    end

    def landing_queue_position_sort?
      landing_queue_visible? && sort_value(dashboard_sort(:job), "column") == "landing_queue_position"
    end

    def landing_queue_sorted_jobs(scope)
      direction = sort_value(dashboard_sort(:job), "direction") == "asc" ? :asc : :desc
      sorted = scope.reorder(
        Arel.sql("CASE WHEN jobs.landing_queue_entry_position IS NULL THEN 1 ELSE 0 END ASC"),
        Job.arel_table[:landing_queue_entry_position].public_send(direction),
        Job.arel_table[:id].public_send(direction)
      )
      paginate(sorted)
    end

    def default_sort(scope, subject_name, direction)
      case subject_name.to_s
      when "epic"
        scope.reorder(Epic.arel_table[:updated_at].public_send(direction), Epic.arel_table[:id].public_send(direction))
      when "workflow"
        scope.reorder(Workflow.arel_table[:started_at].public_send(direction), Workflow.arel_table[:id].public_send(direction))
      else
        scope.reorder(Job.arel_table[:created_at].public_send(direction), Job.arel_table[:id].public_send(direction))
      end
    end

    def paginate(scope, limit_extra: false)
      scope.offset((page - 1) * PER_PAGE).limit(PER_PAGE + (limit_extra ? 1 : 0))
    end

    def rows_only_job_result?
      section == "rows" && subject == "job" && view == "list" && !landing_queue_position_sort?
    end

    def estimated_total_from_page!(records)
      has_next_page = records.length > PER_PAGE
      records.pop if has_next_page

      offset = (page - 1) * PER_PAGE
      offset + records.length + (has_next_page ? 1 : 0)
    end

    def preload_job_runtime_state(jobs)
      job_ids = jobs.map(&:id)
      @job_runtime_workflow_counts_by_job_id = PerformanceLogging.phase("dashboard_jobs.preload.workflow_counts", count: job_ids.size) do
        job_ids.empty? ? {} : Workflow.where(job_id: job_ids).group(:job_id).count
      end
      @job_runtime_cost_snapshots_by_job_id = PerformanceLogging.phase("dashboard_jobs.preload.cost_snapshots", count: job_ids.size) do
        job_cost_snapshots_by_job_id(job_ids)
      end
      @job_runtime_latest_runs_by_job_id = PerformanceLogging.phase("dashboard_jobs.preload.latest_runs", count: job_ids.size) { latest_runs_for_jobs(jobs) }
      @job_runtime_latest_workflow_ids_by_job_id = PerformanceLogging.phase("dashboard_jobs.preload.latest_workflow_ids", count: job_ids.size) do
        job_ids.empty? ? {} : Workflow.where(job_id: job_ids).group(:job_id).maximum(:id)
      end
      @job_runtime_latest_workflows_by_job_id = PerformanceLogging.phase("dashboard_jobs.preload.latest_workflows", count: job_ids.size) { latest_workflows_for_jobs(jobs) }
      run_ids = @job_runtime_latest_runs_by_job_id.values.map(&:id)
      @job_runtime_run_diagnostics_by_run_id = PerformanceLogging.phase("dashboard_jobs.preload.run_diagnostics", count: run_ids.size) do
        run_ids.empty? ? {} : RunDiagnostic.where(run_id: run_ids).index_by(&:run_id)
      end
      direct_running_job_ids = PerformanceLogging.phase("dashboard_jobs.preload.direct_running_jobs", count: job_ids.size) do
        job_ids.empty? ? [] : Run.where(job_id: job_ids, state: "running").distinct.pluck(:job_id)
      end
      work_unit_snapshot = PerformanceLogging.phase("dashboard_jobs.preload.work_unit_snapshot", count: job_ids.size) do
        WorkUnits::Ownership.snapshot_for_job_ids(job_ids)
      end
      @job_runtime_active_job_ids = PerformanceLogging.phase("dashboard_jobs.preload.active_jobs", count: job_ids.size) do
        (direct_running_job_ids | work_unit_snapshot.runnable_job_ids.to_a).index_with(true)
      end
      @job_runtime_running_job_ids = PerformanceLogging.phase("dashboard_jobs.preload.running_jobs", count: job_ids.size) do
        (direct_running_job_ids | work_unit_snapshot.running_job_ids.to_a).index_with(true)
      end
      @job_runtime_paused_job_ids = PerformanceLogging.phase("dashboard_jobs.preload.paused_jobs", count: job_ids.size) { paused_job_ids(job_ids, work_unit_snapshot: work_unit_snapshot).index_with(true) }
      @job_runtime_active_workflow_trigger_kinds_by_job_id = PerformanceLogging.phase("dashboard_jobs.preload.active_workflow_triggers", count: job_ids.size) do
        work_unit_snapshot.active_trigger_kinds_by_job_id
      end
      @job_runtime_active_repair_work_by_job_id = PerformanceLogging.phase("dashboard_jobs.preload.active_repair_work", count: job_ids.size) do
        work_unit_snapshot.active_repair_work_by_job_id
      end
      @job_runtime_active_landing_work_by_job_id = PerformanceLogging.phase("dashboard_jobs.preload.active_landing_work", count: job_ids.size) do
        work_unit_snapshot.active_landing_work_by_job_id
      end
      if view == "list"
        @workflow_progress = WorkflowProgress.for_workflows(jobs.filter_map { |job| latest_workflow_for(job) })
      end
      @job_runtime_active_landing_lane_job_ids = PerformanceLogging.phase("dashboard_jobs.preload.active_landing_lanes", count: job_ids.size) do
        work_unit_snapshot.active_landing_lane_job_ids.index_with(true)
      end
      repo_memberships = PerformanceLogging.phase("dashboard_jobs.preload.repository_memberships", count: job_ids.size) do
        repository_memberships_for_repos(jobs)
      end
      @job_runtime_repository_memberships_by_repo_and_user = repo_memberships.index_by { |membership| [ membership.repository_id, membership.user_id ] }
      @job_runtime_repository_membership_counts_by_repo_id = repo_memberships.group_by(&:repository_id).transform_values(&:size)
    end

    # Batches the RepositoryMembership lookups for every job row. Fetched by repository_id only (not narrowed to job owners) so the same
    # single query also backs the repository_json "multiple_members" flag
    # (see #repository_multiple_members?) without a second query per repo.
    def repository_memberships_for_repos(jobs)
      repo_ids = jobs.filter_map(&:repository_id).uniq
      return [] if repo_ids.empty?

      RepositoryMembership.where(repository_id: repo_ids).to_a
    end

    def paused_job_ids(job_ids, work_unit_snapshot: nil)
      return [] if job_ids.empty?

      # Scope to WorkUnit::PAUSE_BLOCKED_REASONS (manual_pause,
      # provider_availability) so the per-row "paused" summary_state matches
      # the "Paused" smart folder — a job blocked for admission_control or
      # other ordinary scheduling contention is not "paused" here either.
      blocked_work_unit_ids = work_unit_snapshot&.blocked_job_ids(reasons: WorkUnit::PAUSE_BLOCKED_REASONS) ||
        WorkUnits::Ownership.blocked_job_ids(job_ids, reasons: WorkUnit::PAUSE_BLOCKED_REASONS)
      latest_by_job = @job_runtime_latest_workflows_by_job_id || latest_workflows_by_job_id(job_ids)
      artifact_paused_ids = latest_by_job.values.select do |workflow|
        workflow.running? && !workflow.landing_workflow? && workflow_pause_artifact?(workflow)
      end.map(&:job_id) - @job_runtime_active_job_ids.keys

      (blocked_work_unit_ids.to_a | artifact_paused_ids) - @job_runtime_active_job_ids.keys
    end

    def latest_runs_for_jobs(jobs)
      job_ids = jobs.map(&:id)
      return {} if job_ids.empty?

      latest_ids = Run.where(job_id: job_ids).group(:job_id).maximum(:id).values
      latest_ids.empty? ? {} : Run.where(id: latest_ids).select(:id, :job_id, :state, :finished_at, :updated_at).index_by(&:job_id)
    end

    def job_cost_snapshots_by_job_id(job_ids)
      return {} if job_ids.empty?

      rows = Run
        .where(job_id: job_ids)
        .group(:job_id)
        .pluck(
          :job_id,
          Arel.sql("COUNT(cost_usd)"),
          Arel.sql("COALESCE(SUM(cost_usd), 0)")
        )

      rows.to_h do |job_id, billed_runs_count, total_cost_usd|
        [
          job_id,
          {
            billed_runs_count: billed_runs_count.to_i,
            total_cost_usd: total_cost_usd.to_d
          }
        ]
      end
    end

    def latest_workflows_by_job_id(job_ids)
      return {} if job_ids.empty?

      ranked = Workflow
        .where(job_id: job_ids)
        .select(
          "workflows.id",
          "workflows.job_id",
          "ROW_NUMBER() OVER (PARTITION BY workflows.job_id ORDER BY (workflows.finished_at IS NULL) DESC, workflows.finished_at DESC, workflows.id DESC) AS syrus_row_number"
        )
      selected_ids = Workflow
        .from("(#{ranked.to_sql}) workflows")
        .where("syrus_row_number = 1")
        .pluck(:id)
      selected_ids.empty? ? {} : Workflow
        .where(id: selected_ids)
        .select(:id, :job_id, :state, :trigger_kind, :agent_provider, :created_at, :started_at, :finished_at, :failure_count, :failure_reason, :cleaned_up_at)
        .preload(:workflow_artifact_values)
        .index_by(&:job_id)
    end

    def latest_workflows_for_jobs(jobs)
      latest_workflows_by_job_id(jobs.map(&:id))
    end

    def active_workflow_trigger_kinds_by_job_id(job_ids)
      WorkUnits::Ownership.active_trigger_kinds_by_job_id(job_ids)
    end

    def total_pages(total)
      return 1 if total.to_i.zero?

      (total.to_f / PER_PAGE).ceil
    end

    def paths_json
      {
        dashboard_path: dashboard_path_for(subject),
        dashboard_jobs_path: dashboard_jobs_path,
        dashboard_epics_path: dashboard_epics_path,
        dashboard_workflows_path: dashboard_workflows_path,
        new_epic_path: new_epic_path,
        new_job_path: new_job_path,
        app_dashboard_path: "/api/v1/app/dashboard"
      }
    end

    def dashboard_path_for(target_subject, extra = {})
      extra = ownership_query_params.merge(extra)
      case target_subject.to_s
      when "epic"
        dashboard_epics_path(extra)
      when "workflow"
        dashboard_workflows_path(extra)
      else
        dashboard_jobs_path(extra)
      end
    end

    def ownership_query_params
      query = { ownership_scope: ownership_scope }
      query[:owner_id] = selected_owner_user.id if ownership_scope == "user"
      query
    end

    def repository_json(repository)
      {
        id: repository.id,
        slug: repository.slug,
        repository_path: repository_path(repository),
        multiple_members: repository_multiple_members?(repository)
      }
    end

    # Job listings already batch a single repository_memberships query via
    # preload_job_runtime_state (see #repository_memberships_for_repos); reuse
    # those counts when available. Other subjects (epic, workflow) fall back
    # to a per-repository-id memoized COUNT query, capped at one query per
    # distinct repository per request.
    def repository_multiple_members?(repository)
      count = @job_runtime_repository_membership_counts_by_repo_id&.[](repository.id)
      return count > 1 if count

      @repository_multiple_members_by_id ||= {}
      @repository_multiple_members_by_id.fetch(repository.id) do
        @repository_multiple_members_by_id[repository.id] = repository.repository_memberships.count > 1
      end
    end

    def tag_json(tag)
      {
        id: tag.id,
        name: tag.name,
        color: tag.color
      }
    end

    def owner_user_json(owner)
      return nil unless owner

      {
        id: owner.id,
        name: owner.display_name,
        email_address: owner.email_address
      }
    end

    def summary_state(job)
      return "preempted" if job.closure_reason == "preempted"
      return "preempted" if job.closure_reason&.start_with?("external_pr_")
      return job.state if job.closed?
      return "repairing" if job.failed? && active_repair_work_for(job)
      return "landing" if job.landing? || active_landing_lane_for?(job)
      return "running" if job_running_runtime_work?(job)
      return "paused" if job_apparently_paused?(job)

      job.state
    end

    def active_workflow_trigger_kind(job)
      state = summary_state(job)
      active_landing_work = active_landing_work_for(job)
      return active_landing_work.kind if active_landing_work
      return nil unless state.in?(%w[running repairing landing])

      if defined?(@job_runtime_active_workflow_trigger_kinds_by_job_id)
        return active_repair_work_for(job)&.kind || @job_runtime_active_workflow_trigger_kinds_by_job_id[job.id]
      end

      return active_repair_work_for(job)&.kind if job.failed?

      latest = latest_workflow_for(job)
      return latest.trigger_kind if latest&.state.in?(%w[queued running])

      job.active_workflow_trigger_kind
    end

    def active_repair_work_for(job)
      if defined?(@job_runtime_active_repair_work_by_job_id)
        return @job_runtime_active_repair_work_by_job_id[job.id]
      end

      WorkUnits::Ownership.active_repair_work_for_job(job)
    end

    def active_landing_work_for(job)
      if defined?(@job_runtime_active_landing_work_by_job_id)
        return @job_runtime_active_landing_work_by_job_id[job.id]
      end

      WorkUnits::Ownership.active_landing_work_for_job(job)
    end

    def active_landing_lane_for?(job)
      return @job_runtime_active_landing_lane_job_ids.key?(job.id) if defined?(@job_runtime_active_landing_lane_job_ids)

      active_work = active_landing_work_for(job)
      active_work && WorkUnitLock.active
        .where(work_unit_id: active_work.work_unit.id)
        .where("lock_key LIKE ?", "landing:repository:%")
        .exists?
    end

    def latest_workflow_for(job)
      active_landing_work = active_landing_work_for(job)
      return active_landing_work.workflow if active_landing_work&.workflow

      return @job_runtime_latest_workflows_by_job_id[job.id] if defined?(@job_runtime_latest_workflows_by_job_id)

      job.latest_workflow
    end

    def latest_workflow_id_for(job)
      latest_workflow_for(job)&.id
    end

    def latest_workflow_state_for(job)
      latest_workflow_for(job)&.state || "queued"
    end

    def latest_workflow_trigger_kind_for(job)
      latest_workflow_for(job)&.trigger_kind
    end

    def latest_workflow_started_at_for(job)
      latest_workflow_for(job)&.started_at
    end

    def job_apparently_paused?(job)
      if defined?(@job_runtime_active_job_ids)
        return false if job_running_runtime_work?(job)
        return @job_runtime_paused_job_ids.key?(job.id)
      end

      return false if job_running_runtime_work?(job)
      return true if WorkUnits::Ownership.blocked_for_job?(job, reasons: WorkUnit::PAUSE_BLOCKED_REASONS)
      return false if job.active_runtime_work?

      workflow = job.latest_workflow
      workflow&.running? && !workflow.landing_workflow? && workflow_pause_artifact?(workflow)
    end

    def job_running_runtime_work?(job)
      if defined?(@job_runtime_running_job_ids)
        return @job_runtime_running_job_ids.key?(job.id)
      end

      job.runs.where(state: "running").exists? ||
        WorkUnits::Ownership.active_units_for_job(job).any?(&:running?)
    end

    # Presence alone isn't enough here: WorkUnits::StartBlock#reason returns
    # the live WorkUnit's blocked_reason when present, or else a raw legacy
    # artifact reason string (e.g. "workflow_admission_budget") -- either way
    # it can be any BLOCKED_REASONS-equivalent value, not just a genuine
    # pause. WorkUnits::StartBlock.pause_reason? resolves to the canonical
    # WorkUnit reason and checks it against the same PAUSE_BLOCKED_REASONS
    # allowlist the "Paused" smart folder uses, so an admission_control/
    # resource_safety/etc. artifact doesn't read as "paused" here either.
    def workflow_pause_artifact?(workflow)
      WorkUnits::StartBlock.pause_reason?(WorkUnits::StartBlock.for(workflow).reason)
    end

    def ownership_param_present?
      params.key?(:scope) || params.key?(:ownership_scope) || params.key?(:owner_id) || params.key?(:owner_user_id)
    end

    def legacy_scope_param?
      params.key?(:scope) && !params.key?(:ownership_scope)
    end

    def normalize_subject(value)
      normalized = value.to_s.singularize
      normalized.presence_in(SUBJECTS)
    end

    def sort_value(sort, key)
      sort[key] || sort[key.to_sym]
    end

    # Precomputes true epic-level job counts for a batch of jobs, storing them
    # in @epic_job_counts and @epic_landed_job_counts for use by job_epic_json.
    # Runs two aggregate queries (one per count) keyed on epic_id so that
    # serializing N jobs with epics never causes N+1 queries, and the counts
    # reflect the full epic (not the filtered dashboard payload).
    def preload_epic_job_counts(jobs)
      epic_ids = jobs.filter_map(&:epic_id).uniq
      return if epic_ids.empty?

      visible_jobs = Job.visible_to(user).where(epic_id: epic_ids)
      @epic_job_counts = visible_jobs.group(:epic_id).count
      @epic_landed_job_counts = visible_jobs.where(state: "closed")
                                   .where(closure_reason: Epic::MERGED_JOB_CLOSURE_REASONS)
                                   .group(:epic_id).count
    end

    def preload_epic_dashboard_job_stats(epics)
      epic_ids = epics.map(&:id)
      @epic_dashboard_job_stats_by_epic_id = {}
      return if epic_ids.empty?

      visible_jobs = Job.visible_to(user).where(epic_id: epic_ids)
      total_counts = visible_jobs.group(:epic_id).count
      max_commits_behind = visible_jobs.where(parent_job_id: nil).group(:epic_id).maximum(:commits_behind_base)
      grouped_counts = visible_jobs.group(:epic_id, :state, :closure_reason).count
      blocked_counts = blocked_epic_child_counts(epic_ids)
      dependency_records = EpicDependency
                             .where(epic_id: epic_ids)
                             .select(:id, :epic_id, :depends_on_epic_id, :derived)
                             .to_a
      @epic_dependency_counts_by_epic_id = EpicDependency.effective(dependency_records).each_with_object(Hash.new(0)) do |dependency, counts|
        counts[dependency.epic_id] += 1
      end

      epic_ids.each do |epic_id|
        @epic_dashboard_job_stats_by_epic_id[epic_id] = {
          jobs_count: total_counts.fetch(epic_id, 0),
          landed_jobs_count: 0,
          successful_closed_jobs_count: 0,
          bad_closed_jobs_count: 0,
          open_jobs_count: 0,
          blocked_child_count: blocked_counts.fetch(epic_id, 0),
          job_state_counts: Hash.new(0),
          max_commits_behind_base: max_commits_behind[epic_id]
        }
      end

      grouped_counts.each do |(epic_id, state, closure_reason), count|
        stats = @epic_dashboard_job_stats_by_epic_id.fetch(epic_id)
        normalized_state = if closure_reason == "preempted" || closure_reason&.start_with?("external_pr_")
                             "preempted"
        else
                             state
        end
        stats[:job_state_counts][normalized_state] += count
        stats[:open_jobs_count] += count unless state == "closed"
        stats[:landed_jobs_count] += count if state == "closed" && Epic::MERGED_JOB_CLOSURE_REASONS.include?(closure_reason)
        stats[:successful_closed_jobs_count] += count if state == "closed" && Epic::SUCCESSFUL_JOB_CLOSURE_REASONS.include?(closure_reason)
        stats[:bad_closed_jobs_count] += count if state == "closed" && !Epic::MERGED_JOB_CLOSURE_REASONS.include?(closure_reason)
      end

      @epic_dashboard_job_stats_by_epic_id.each_value do |stats|
        stats[:job_state_counts] = stats[:job_state_counts].to_h
      end
    end

    def preload_workflow_step_counts(workflows)
      workflow_ids = workflows.map(&:id)
      @workflow_step_counts_by_workflow_id = {}
      return if workflow_ids.empty?

      @workflow_step_counts_by_workflow_id = Step.where(workflow_id: workflow_ids).group(:workflow_id).count
    end

    def blocked_epic_child_counts(epic_ids)
      Job.visible_to(user)
        .joins(:epic)
        .where(epic_id: epic_ids)
        .where("#{epic_release_blocking_sql} OR (jobs.dependencies_overridden_at IS NULL AND #{job_dependency_blocking_exists_sql('jobs')})")
        .group(:epic_id)
        .count
    end
  end
end
