module Api
  module V1
    module App
      module Admin
        class MonitorTemplatesController < MonitorsApiController
          def index
            render json: { templates: ::Monitors::Template.includes(:current_version, :monitors).order(:name).map { |template| serialize(template) } }
          end

          def create
            result = rules.create_template(name: body["name"].to_s, definition: body["definition"], variable_names: body["variable_names"], actor: actor)
            return refuse(result.refusals) unless result.ok?
            render json: { template: serialize(result.value.template.reload) }, status: :created
          end

          def update
            template = ::Monitors::Template.find(params[:id])
            result = rules.update_template(template, definition: body["definition"], variable_names: body["variable_names"], monitor_variables: body["monitor_variables"] || {}, actor: actor)
            return refuse(result.refusals) unless result.ok?
            render json: { template: serialize(template.reload), monitor_versions: result.value.monitor_outcomes.map { |outcome| { monitor_id: outcome.monitor.id, version: outcome.version&.number, held_for_approval: outcome.held_for_approval? } } }
          end

          private

          def serialize(template)
            version = template.current_version
            monitors = template.monitors.map { |monitor| { id: monitor.id, name: monitor.name, variables: monitor.template_variables || {} } }
            { id: template.id, name: template.name, version_number: version&.number, variable_names: version&.variable_names || [], definition: version&.definition, monitors_count: monitors.size, monitors: monitors, updated_at: template.updated_at&.iso8601 }
          end
        end
      end
    end
  end
end
