module Api
  module V1
    module App
      module Admin
        # Admin-wide agent sessions feed: every agentic Run on the instance,
        # regardless of the admin's own repository memberships. `#artifacts`
        # exists because the admin surface can list sessions on repositories
        # the admin has no membership on, so it can't reuse the
        # repository-ownership-scoped `jobs#run_artifacts` route the way the
        # operator surface does. It shares ::App::RunArtifactsPayload with
        # that route so the two payload shapes (feeding the same
        # RunTranscriptLogs component) can't silently drift apart -- only the
        # authorization/lookup path differs, not the JSON shape.
        class AgentActivityController < Syrus::Host::AppAdminController
          def show
            return head :forbidden if current_invocation_context

            agent = ::AgentActivity::SessionsQuery.find_visible(id: params[:id], scope: :admin, user: Syrus::Host::Current.user)
            return head :not_found unless agent

            render json: serialize(agent)
          end

          def sessions
            filter = current_filter
            if params[:section] == "chrome"
              render json: chrome_payload(filter)
              return
            end
            result = ::AgentActivity::SessionsQuery.call(
              scope: :admin,
              user: Syrus::Host::Current.user,
              filter: filter,
              page: params[:page],
              per: params[:per]
            )

            sessions = result[:rows].map { |agent| serialize(agent) }
            payload = {
              sessions: sessions.map { |row| row.merge(job: row[:job]&.slice(:id), repository: row[:repository]&.slice(:id)) },
              jobs: sessions.filter_map { |row| row[:job] }.uniq { |job| job[:id] }.index_by { |job| job[:id] },
              repositories: sessions.filter_map { |row| row[:repository] }.uniq { |repository| repository[:id] }.index_by { |repository| repository[:id] },
              total: result[:total],
              page: result[:page],
              per: result[:per],
              running_count: result[:running_count]
            }
            payload.merge!(chrome_payload(filter)) unless params[:section] == "rows"
            fresh_when(etag: payload, public: false)
            render json: payload unless performed?
          end

          def artifacts
            run = Syrus::Host::RunRecord.select(:id, :job_id, :step_id, :base_sha, :head_sha, :state, :updated_at, :prompt).includes(:job, step: :workflow).find_by(id: params[:run_id])
            unless run
              render_error("not_found", "Run not found.", status: :not_found)
              return
            end

            artifact = params[:artifact].presence || "transcript"
            max_sequence = run.job_logs.maximum(:sequence) if artifact == "transcript"
            validator = artifact == "transcript" ? [ max_sequence, run.state, run.updated_at, run.job.closed? ] : [ run.updated_at, artifact ]
            return unless stale?(etag: [ "run-artifact", run.id, artifact, validator, params[:page], params[:per], params[:after_sequence], params[:full] ], public: false)

            render json: Syrus::Host::RunArtifactsPayload.build(
              run: run,
              artifact: artifact,
              page: params[:page],
              per: params[:per],
              after_sequence: params[:after_sequence],
              full: params[:full]
            )
          end

          private

          def chrome_payload(filter)
            {
              filter: filter.to_h,
              filter_schema: ::AgentActivity::Filter.schema,
              active_smart_folder_id: active_smart_folder&.id,
              smart_folders: smart_folders(:admin)
            }
          end

          def current_filter
            @current_filter ||= Syrus::Host::Filters::SmartFolderResolution.call(
              filter_class: ::AgentActivity::Filter, subject: ::AgentActivity::SmartFolders::SUBJECT,
              params: params, active_smart_folder: active_smart_folder, user: Syrus::Host::Current.user
            ).filter
          end

          def active_smart_folder
            @active_smart_folder ||= begin
              explicit_folder = Syrus::Host::SmartFolderNavigation.active_folder(
                subject: ::AgentActivity::SmartFolders::SUBJECT,
                user: Syrus::Host::Current.user,
                params: params
              )
              explicit_folder || default_smart_folder
            end
          end

          def smart_folders(scope)
            Syrus::Host::SmartFolder.ensure_builtins_for_subject!(::AgentActivity::SmartFolders::SUBJECT)
            base_scope = ::AgentActivity::SessionsQuery.visible_relation(scope: scope, user: Syrus::Host::Current.user)
            Syrus::Host::SmartFolderNavigation.new(
              subject: ::AgentActivity::SmartFolders::SUBJECT,
              user: Syrus::Host::Current.user,
              active_folder: active_smart_folder,
              base_scope: base_scope,
              filter_class: ::AgentActivity::Filter,
              count_provider: ->(folder) do
                ::AgentActivity::SessionsQuery.count_for_smart_folder(base_scope, folder)
              end
            ).folders.map do |folder|
              folder.merge(path: folder.fetch(:path).sub(%r{\A/agent_activity}, "/admin/agent_activity"))
            end
          end

          def serialize(agent)
            ::AgentActivity::SessionSerializer.call(
              agent,
              scope: :admin
            )
          end

          def default_smart_folder
            return if smart_folder_param_present?
            return if params[Syrus::Host::Filters::QueryParam::PARAM_NAME].present?

            ::AgentActivity::SmartFolders.default_folder
          end

          def smart_folder_param_present?
            params.key?(:smart_folder_id) || params.key?("smart_folder_id")
          end
        end
      end
    end
  end
end
