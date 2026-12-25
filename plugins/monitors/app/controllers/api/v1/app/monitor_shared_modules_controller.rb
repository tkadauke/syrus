module Api
  module V1
    module App
      # Shared script modules: versioned helper source that monitors list under
      # `modules`. Saving a new version type-checks the source in the rule
      # service; a module that fails to type-check is refused.
      class MonitorSharedModulesController < MonitorsBaseController
        before_action :require_operator, only: %i[create update]

        def index
          render json: { shared_modules: ::Monitors::SharedModule.includes(:current_version).order(:name).map { |record| payload(record) }, can_change: operator? }
        end

        def create
          result = rules.create_shared_module(name: params[:name].to_s, source: params[:source].to_s, description: params[:description].presence, actor: actor)
          respond_with_result(result, status: :created) { |version| { shared_module: payload(version.shared_module) } }
        end

        def update
          record = ::Monitors::SharedModule.find(params[:id])
          result = rules.update_shared_module(record, source: params[:source].to_s, actor: actor)
          respond_with_result(result) { |version| { shared_module: payload(version.shared_module) } }
        end

        private

        def payload(record)
          { id: record.id, name: record.name, description: record.description, version_number: record.current_version&.number, source: record.source.to_s }
        end
      end
    end
  end
end
