module Api
  module V1
    module App
      module Admin
        # Creating and changing a monitor, trying a definition with a dry run,
        # running one now, and disabling or enabling a monitor or one step.
        # Every action is one rule-service call.
        class MonitorEditsController < MonitorsApiController
          # The editor's starting point: the current definition and the settings
          # around it, plus the newest version that is held for approval.
          def show
            render json: ::Monitors::EditorState.new(monitor).call
          end

          # What the editor offers: the targets, the shared modules and the
          # values a setting may take.
          def options
            render json: ::Monitors::EditorOptions.call
          end

          def create
            target = ::Monitors::Target.find_by(id: body["target_id"])
            return refuse_with(:target_unknown, path: [ "target_id" ], id: body["target_id"].to_s) unless target

            result = if body["template_id"]
              template = ::Monitors::Template.find_by(id: body["template_id"])
              return refuse_with(:template_unknown, path: [ "template_id" ], id: body["template_id"].to_s) unless template
              rules.create_monitor_from_template(name: body["name"].to_s, target: target, template: template, variables: body["variables"] || {}, settings: settings, actor: actor)
            else
              rules.create_monitor(name: body["name"].to_s, target: target, definition: body["definition"], settings: settings, actor: actor)
            end
            render_update(result, status: :created)
          end

          def update
            result = rules.update_monitor(monitor, definition: body["definition"], settings: settings, actor: actor)
            render_update(result, status: :ok)
          end

          # Runs the unsaved definition against its target. The result is read
          # through the run inspector like any run.
          def dry_run
            target = ::Monitors::Target.find_by(id: body["target_id"])
            return refuse_with(:target_unknown, path: [ "target_id" ], id: body["target_id"].to_s) unless target

            result = rules.dry_run(body["definition"], target: target)
            return refuse(result.refusals) unless result.ok?

            render json: { run: ::Monitors::RunSummary.call(result.value) }, status: :created
          end

          def run_now
            result = rules.run_now(monitor)
            return refuse(result.refusals, status: :conflict) unless result.ok?

            render json: { run: ::Monitors::RunSummary.call(result.value) }, status: :created
          end

          def disable
            expiry, invalid = parse_time(body["until"])
            return refuse(invalid) if invalid

            result = rules.set_monitor_enabled(monitor, enabled: false, reason: body["reason"].to_s, until_time: expiry)
            return refuse(result.refusals) unless result.ok?

            rules.cancel_runs_of(monitor, reason: "operator_request")
            render json: { monitor: { id: monitor.id, enabled: monitor.enabled? } }
          end

          def enable
            result = rules.set_monitor_enabled(monitor, enabled: true)
            return refuse(result.refusals) unless result.ok?

            render json: { monitor: { id: monitor.id, enabled: monitor.enabled? } }
          end

          def disable_step = change_step(enabled: false)

          def enable_step = change_step(enabled: true)

          private

          def monitor
            @monitor ||= ::Monitors::Monitor.includes(:target, :current_version).find(params[:id])
          end

          def settings = body["settings"].is_a?(Hash) ? body["settings"] : {}

          def change_step(enabled:)
            expiry, invalid = parse_time(body["until"])
            return refuse(invalid) if invalid

            result = rules.set_step_enabled(monitor, step_id: params[:step_id], enabled: enabled, reason: body["reason"].to_s, until_time: expiry, actor: actor)
            render_update(result, status: :ok)
          end

          def render_update(result, status:)
            return refuse(result.refusals) unless result.ok?

            outcome = result.value
            render json: ::Monitors::EditorState.outcome(outcome), status: status
          end
        end
      end
    end
  end
end
