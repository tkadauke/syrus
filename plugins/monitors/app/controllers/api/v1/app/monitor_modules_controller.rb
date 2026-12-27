module Api
  module V1
    module App
        # Shared script modules: helpers attached to several monitors. Each
        # save is a new immutable version, type-checked first.
        class MonitorModulesController < MonitorsApiController
          def index
            modules = ::Monitors::SharedModule.includes(:current_version).order(:name)
            render json: { modules: modules.map { |shared| ::Monitors::ModuleView.call(shared) } }
          end

          def create
            result = rules.create_shared_module(name: body["name"].to_s, source: body["source"], description: body["description"].presence, actor: actor)
            return refuse(result.refusals) unless result.ok?

            render json: { module: ::Monitors::ModuleView.call(result.value.shared_module) }, status: :created
          end

          def update
            result = rules.update_shared_module(shared_module, source: body["source"], actor: actor)
            return refuse(result.refusals) unless result.ok?

            render json: { module: ::Monitors::ModuleView.call(shared_module.reload) }
          end

          private

          def shared_module = @shared_module ||= ::Monitors::SharedModule.find(params[:id])
        end
    end
  end
end
