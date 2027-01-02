module Admin
  module SpawnedProcesses
    class Payload
      PER_PAGE = 100
      MAX_PER_PAGE = 200
      SORTS = {
        "kind" => { kind: :asc },
        "command" => { command: :asc },
        "chat_session_id" => { chat_session_id: :asc },
        "workdir" => { workdir: :asc },
        "hostname" => { hostname: :asc },
        "started_at" => { started_at: :asc },
        "last_chunk_at" => { last_chunk_at: :asc },
        "duration" => { duration_s: :asc },
        "exit_status" => { exit_status: :asc },
        "outcome" => { outcome: :asc },
        "kill_requested_at" => { kill_requested_at: :asc },
        "wall_timeout_s" => { wall_timeout_s: :asc },
        "silent_timeout_s" => { silent_timeout_s: :asc }
      }.freeze
      DEFAULT_SORT = "started_at"

      def initialize(params:, user:, per_page: PER_PAGE, default_to_running: false, ensure_builtins: false)
        @params = params
        @user = user
        @per_page = normalized_per_page(per_page)
        @default_to_running = default_to_running
        @ensure_builtins = ensure_builtins
      end

      def index
        PerformanceLogging.phase("admin_processes_payload") do
          PerformanceLogging.phase("admin_processes.ensure_builtins") { SmartFolder.ensure_spawned_process_builtins! } if ensure_builtins
          active_folder = PerformanceLogging.phase("admin_processes.active_folder") { active_smart_folder }
          base_scope = SpawnedProcess.all
          filter = PerformanceLogging.phase("admin_processes.display_filter") { display_filter(active_folder) }
          filtered = filter.apply(base_scope)
          total = PerformanceLogging.phase("admin_processes.total") { filtered.count }
          scope = apply_sort(filtered)
                    .includes(:agent, :job, workflow: [ :job, :user ], chat_session: :user)
                    .offset(offset)
                    .limit(@per_page)

          processes = PerformanceLogging.phase("admin_processes.load_processes") { scope.to_a }
          PerformanceLogging.phase("admin_processes.owner_user_cache") { warm_owner_user_cache(processes) }

          {
            filter: filter.to_h,
            controls: PerformanceLogging.phase("admin_processes.controls") { controls_json },
            processes: PerformanceLogging.phase("admin_processes.serialize_processes") {
              processes.map { |process| serialize(process) }
            },
            running_total: PerformanceLogging.phase("admin_processes.running_total") { spawned_process_counts.fetch(:running) },
            total: total,
            pagination: pagination_payload(total),
            sort: sort_payload,
            active_smart_folder_id: active_folder&.id,
            smart_folders: PerformanceLogging.phase("admin_processes.smart_folders") { smart_folders(base_scope, active_folder) }
          }
        end
      end

      def show(id)
        serialize(SpawnedProcess.find(id), include_host_metrics: true)
      end

      def kill(id, user:)
        process = SpawnedProcess.find(id)
        return already_finished_payload(process) if process.finished?

        process.request_kill!(user: user)
        serialize(process.reload, include_host_metrics: true)
      end

      private

      attr_reader :params, :user, :default_to_running, :ensure_builtins

      def normalized_per_page(default)
        raw = params[:per_page].to_i
        value = raw.positive? ? raw : default
        [ value, MAX_PER_PAGE ].min
      end

      def page
        [ params[:page].to_i, 1 ].max
      end

      def offset
        (page - 1) * @per_page
      end

      def sort_column
        SORTS.key?(params[:sort].to_s) ? params[:sort].to_s : DEFAULT_SORT
      end

      def sort_direction
        params[:direction].to_s == "asc" ? "asc" : "desc"
      end

      def apply_sort(scope)
        order = SORTS.fetch(sort_column)
        direction = sort_direction.to_sym
        scope.order(order.transform_values { direction }).order(id: direction)
      end

      def sort_payload
        {
          column: sort_column,
          direction: sort_direction
        }
      end

      def pagination_payload(total)
        total_pages = (total.to_f / @per_page).ceil
        {
          page: page,
          per_page: @per_page,
          total: total,
          total_pages: total_pages,
          has_previous_page: page > 1,
          has_next_page: total_pages > page,
          previous_page: page > 1 ? page - 1 : nil,
          next_page: total_pages > page ? page + 1 : nil,
          first_item: total.zero? ? 0 : offset + 1,
          last_item: [ offset + @per_page, total ].min
        }
      end

      def active_smart_folder
        explicit_folder = ::Admin::SmartFolderNavigation.active_folder(subject: :spawned_process, user: user, params: params)
        return explicit_folder if explicit_folder
        return nil unless default_to_running
        return nil if explicit_smart_folder_requested? || explicit_filter_requested?

        default_running_folder
      end

      # Bare `/admin/processes` (no smart_folder_id, no filter chips) lands
      # on the "Running" folder by default in the operator SPA so the
      # operator sees active work first. The "All" nav link marks its
      # request explicitly (an empty `smart_folder_id` param) so it isn't
      # swallowed by this default. `default_to_running` is opt-in so the
      # external bearer-token admin API keeps its documented
      # active+recent-1h default (see Api::V1::Admin::SpawnedProcessesController).
      def explicit_smart_folder_requested?
        params.key?(:smart_folder_id) || params.key?("smart_folder_id")
      end

      def explicit_filter_requested?
        params.key?(Filters::QueryParam::PARAM_NAME) || params.key?(Filters::QueryParam::PARAM_NAME.to_s) ||
          ::Admin::SpawnedProcesses::Filter.from_params(params, user: user).active?
      end

      def default_running_folder
        SmartFolder.for_subject(:spawned_process).where(user_id: nil).builtin.find_by(name: "Running")
      end

      def display_filter(active_folder)
        Filters::SmartFolderResolution.call(
          filter_class: ::Admin::SpawnedProcesses::Filter,
          subject: :spawned_process,
          params: params,
          active_smart_folder: active_folder,
          user: user
        ).filter
      end

      def smart_folders(base_scope, active_folder)
        ::Admin::SmartFolderNavigation.new(
          subject: :spawned_process,
          user: user,
          active_folder: active_folder,
          base_scope: base_scope,
          filter_class: ::Admin::SpawnedProcesses::Filter,
          count_provider: ->(folder) { builtin_count_for(folder) }
        ).folders
      end

      def builtin_count_for(folder)
        return nil unless folder.builtin? && folder.user_id.nil?

        case SmartFolder.builtin_key_for(folder.subject_type, folder.name).to_s
        when "running"
          spawned_process_counts.fetch(:running)
        when "stale"
          spawned_process_counts.fetch(:stale)
        when "recently_failed"
          spawned_process_counts.fetch(:recently_failed)
        end
      end

      def spawned_process_counts
        @spawned_process_counts ||= begin
          {
            running: SpawnedProcess.running.count,
            stale: SpawnedProcess.stale.count,
            recently_failed: SpawnedProcess.where(outcome: "failed").where("started_at >= ?", 1.hour.ago).count
          }
        end
      end

      def controls_json
        {
          filter_schema: Filters::Schema.for(subject: :spawned_process, user: user)
        }
      end

      def already_finished_payload(process)
        {
          error: {
            code: "already_finished",
            message: "Process is finalized (#{process.outcome})."
          },
          status: :conflict
        }
      end

      def serialize(process, include_host_metrics: false)
        payload = {
          id: process.id,
          action_revision: process.updated_at.iso8601(6),
          kind: process.kind,
          command: process.redacted_command,
          workdir: process.workdir,
          hostname: process.hostname,
          pid: process.pid,
          pgid: process.pgid,
          started_at: process.started_at&.iso8601,
          last_chunk_at: process.last_chunk_at&.iso8601,
          finished_at: process.finished_at&.iso8601,
          duration_s: process.duration_s,
          exit_status: process.exit_status,
          outcome: process.outcome,
          wall_timeout_s: process.wall_timeout_s,
          silent_timeout_s: process.silent_timeout_s,
          run_id: process.run_id,
          job_id: process.job_id,
          workflow_id: process.workflow_id,
          chat_session_id: process.chat_session_id,
          workflow_slug: process.workflow&.slug,
          workflow_path: process.workflow ? App::WorkflowNavigation.path(process.workflow) : nil,
          stale: process.stale?,
          kill_requested_at: process.kill_requested_at&.iso8601,
          kill_requested_by_user_id: process.kill_requested_by_user_id,
          user: user_payload(owner_user(process)),
          owner: owner_payload(process)
        }
        payload[:host_metrics] = process.host_metrics if include_host_metrics
        payload
      end

      # Best-effort "who does this belong to" summary for the admin UI.
      # Not exhaustive — falls back to nil when a process kind carries no
      # attribution we know how to read yet (e.g. a bare git/deploy command
      # with no run/workflow/chat context).
      def owner_payload(process)
        if process.workflow
          job = process.workflow.job
          return {
            type: "workflow",
            label: "#{App::Presentation.job_slug(job)} · #{job.title}",
            path: App::WorkflowNavigation.path(process.workflow)
          }
        end

        if process.chat_session
          chat = process.chat_session
          return {
            type: "chat",
            label: chat.title.presence || "Chat ##{chat.id}",
            path: "/chats/#{chat.id}"
          }
        end

        if (agent_payload = agent_owner_payload(process))
          return agent_payload
        end

        if process.job
          return {
            type: "job",
            label: "#{App::Presentation.job_slug(process.job)} · #{process.job.title}",
            path: "/jobs/#{App::Presentation.job_slug(process.job)}"
          }
        end

        preview_owner_payload(process)
      end

      def owner_user(process)
        return process.workflow.user if process.workflow
        return process.chat_session.user if process.chat_session
        if (agent_user = agent_owner_user(process))
          return agent_user
        end

        return process.job.user if process.job

        preview_owner_user(process)
      end

      def user_payload(user)
        return nil unless user

        {
          id: user.id,
          label: user.display_name,
          email_address: user.email_address,
          path: "/admin/users/#{user.id}"
        }
      end

      def warm_owner_user_cache(processes)
        preview_processes = processes.select { |process| process.kind == "preview" }
        attribution_values = preview_processes.map { |process| process.resource_attribution || {} }
        @preview_environment_owner_users_by_id = preview_environment_owner_users_by_id(attribution_values.filter_map { |attrs| attrs["preview_environment_id"] })
        @preview_job_users_by_id = users_by_job_id(attribution_values.filter_map { |attrs| attrs["job_id"] })
        @preview_repository_users_by_id = users_by_repository_id(attribution_values.filter_map { |attrs| attrs["repository_id"] })
        warm_agent_owner_cache(processes)
      end

      def warm_agent_owner_cache(processes)
        design_doc_agents = processes.filter_map(&:agent).select do |agent|
          agent.resumable_type == "DesignDocs::DesignDocAgentRun"
        end
        return if design_doc_agents.empty?

        ActiveRecord::Associations::Preloader.new(
          records: design_doc_agents,
          associations: { resumable: [ :design_doc, :requested_by_user ] }
        ).call
      end

      def agent_owner_payload(process)
        resumable = process.agent&.resumable
        return unless resumable.respond_to?(:spawned_process_owner_payload)

        resumable.spawned_process_owner_payload
      end

      def agent_owner_user(process)
        resumable = process.agent&.resumable
        return unless resumable.respond_to?(:spawned_process_owner_user)

        resumable.spawned_process_owner_user
      end

      def preview_owner_user(process)
        return nil unless process.kind == "preview"

        attribution = process.resource_attribution || {}
        if (preview_environment_id = attribution["preview_environment_id"]).present?
          user = preview_environment_owner_users_by_id([ preview_environment_id ]).fetch(preview_environment_id.to_i, nil)
          return user if user
        end

        if (job_id = attribution["job_id"]).present?
          user = users_by_job_id([ job_id ]).fetch(job_id.to_i, nil)
          return user if user
        end

        if (repository_id = attribution["repository_id"]).present?
          users_by_repository_id([ repository_id ]).fetch(repository_id.to_i, nil)
        end
      end

      def preview_environment_owner_users_by_id(ids)
        ids = ids.map { |id| Integer(id, exception: false) }.compact.uniq
        return {} if ids.empty?
        return @preview_environment_owner_users_by_id.slice(*ids) if defined?(@preview_environment_owner_users_by_id)

        PreviewEnvironment.includes(job: :user, repository: :user).where(id: ids).each_with_object({}) do |environment, result|
          result[environment.id] = environment.job&.user || environment.repository&.user
        end
      end

      def users_by_job_id(ids)
        ids = ids.map { |id| Integer(id, exception: false) }.compact.uniq
        return {} if ids.empty?
        return @preview_job_users_by_id.slice(*ids) if defined?(@preview_job_users_by_id)

        Job.includes(:user).where(id: ids).each_with_object({}) do |job, result|
          result[job.id] = job.user
        end
      end

      def users_by_repository_id(ids)
        ids = ids.map { |id| Integer(id, exception: false) }.compact.uniq
        return {} if ids.empty?
        return @preview_repository_users_by_id.slice(*ids) if defined?(@preview_repository_users_by_id)

        Repository.includes(:user).where(id: ids).each_with_object({}) do |repository, result|
          result[repository.id] = repository.user
        end
      end

      def preview_owner_payload(process)
        return nil unless process.kind == "preview"

        attribution = process.resource_attribution || {}
        job_id = attribution["job_id"]
        {
          type: "preview",
          label: job_id ? "Preview · #{App::Presentation.job_slug(job_id)}" : "Preview",
          path: job_id ? "/jobs/#{job_id}" : nil
        }
      end
    end
  end
end
