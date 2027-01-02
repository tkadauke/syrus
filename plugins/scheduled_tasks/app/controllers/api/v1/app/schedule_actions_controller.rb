module Api
  module V1
    module App
      class ScheduleActionsController < Syrus::Host::AppController
        Provider = ScheduledTasks::ScheduleActions
        Stale = Syrus::Host::Actions::Stale
        WRITES = {
          "pause" => ->(task) { task.pause!(reason: "operator") },
          "resume" => ->(task) { task.resume! },
          "delete" => ->(task) { task.soft_delete! },
          "deleteTemplate" => ->(template) { template.destroy! },
          "run" => ->(task) { ScheduledTasks::Fire.new(task).call }
        }.freeze

        def create
          user = Syrus::Host::Current.interactive_user
          raise Stale unless user && user.id == params[:account] && ScheduledTasks.enabled?

          key = params[:command]
          target = params.expect(target: [ :type, :id, :revision ]).to_h
          if (operation = WRITES[key])
            result = Syrus::Host::Actions.with_targets!(
              provider: Provider, command: "scheduled_tasks.schedules.#{key}", account: user.id,
              type: Provider.type(key), targets: [ target ],
              scope: ->(actor) { Provider.scope(actor, key) },
              eligible: ->(actor, record) { Provider.allowed?(actor, key, record) },
              revision: Provider.method(:revision)
            ) { |_, records| operation.call(records.first) }
            # A pile-up policy can consume the occurrence without creating a Job.
            render json: { completed: key != "run" || result.fired? }
          else
            raise Stale unless %w[edit editTemplate duplicate preview previewTemplate].include?(key)
            record = Provider.scope(user, key).find_by(id: target[:id])
            raise Stale unless record && target[:type] == Provider.type(key) && record.id.to_s == target[:id] &&
              Provider.revision(record) == target[:revision] && Provider.allowed?(user, key, record)

            if %w[preview previewTemplate].include?(key)
              render json: { name: record.name, timezone: record.schedule_timezone, runs: Provider.upcoming(key, record) }
            else
              render json: key == "duplicate" ? { repository_id: record.repository_id } : { ready: true }
            end
          end
        rescue Stale
          render_error("stale_action", I18n.t("scheduled_tasks.actions.stale"), status: :conflict)
        end
      end
    end
  end
end
