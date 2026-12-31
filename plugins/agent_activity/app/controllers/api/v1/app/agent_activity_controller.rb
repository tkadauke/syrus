module Api
  module V1
    module App
      # Operator-scoped agent sessions feed: Jobs visible via Job.accessible_to
      # (direct/Team repository membership plus upstream repositories), plus
      # Jobs they effectively own (AgentActivity::SessionsQuery).
      class AgentActivityController < Syrus::Host::AppController
        def show
          return head :forbidden if current_invocation_context

          agent = ::AgentActivity::SessionsQuery.find_visible(id: params[:id], scope: :mine, user: Syrus::Host::Current.user)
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
            scope: :mine,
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

        def chrome_payload(filter)
          {
            filter: filter.to_h,
            filter_schema: ::AgentActivity::Filter.schema,
            active_smart_folder_id: active_smart_folder&.id,
            smart_folders: smart_folders(:mine)
          }
        end

        private :chrome_payload
        private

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
          ).folders
        end

        def serialize(agent)
          ::AgentActivity::SessionSerializer.call(
            agent,
            scope: :mine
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
