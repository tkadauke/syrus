module Api
  module V1
    module App
      class CronTemplatesController < Syrus::Host::AppController
        def index
          templates = ScheduledTasks::CronTemplate.where(user_id: Syrus::Host::Current.user.id).order(:name)
          applied_task_counts = ScheduledTasks::Task.alive.where(cron_template_id: templates.select(:id)).group(:cron_template_id).count
          render json: {
            templates: templates.map { |template| template_index_json(template, applied_tasks_count: applied_task_counts.fetch(template.id, 0)) },
            pr_pileup_policies: ScheduledTasks::CronTemplate::PR_PILEUP_POLICIES
          }
        end

        def show
          template = find_template
          render json: template_detail_payload(template)
        end

        def create
          template = ScheduledTasks::CronTemplate.where(user_id: Syrus::Host::Current.user.id).build(cron_template_params)
          template.skill_args = cron_template_skill_args
          template.structured_intent = unsafe_hash(params.dig(:cron_template, :structured_intent))
          assign_skill_validation_context(template)

          if template.save
            render json: template_detail_payload(template).merge(message: "Template created."), status: :created
          else
            render_error("validation_failed", template.errors.full_messages.to_sentence,
                         status: :unprocessable_content)
          end
        end

        def update
          template = find_template
          binding = params.dig(:cron_template, :action_source)
          ScheduledTasks::ScheduleActions.with_draft(binding, "editTemplate", id: params[:id]) do |locked|
            template = locked if locked
            template.structured_intent = unsafe_hash(params.dig(:cron_template, :structured_intent))
            template.skill_args = cron_template_skill_args unless params.dig(:cron_template, :skill_name).nil?
            assign_skill_validation_context(template)

            if template.update(cron_template_params)
              render json: template_detail_payload(template).merge(message: "Template updated.")
            else
              render_error("validation_failed", template.errors.full_messages.to_sentence,
                           status: :unprocessable_content)
            end
          end
        rescue Syrus::Host::Actions::Stale
          render_error("stale_action", I18n.t("scheduled_tasks.actions.stale"), status: :conflict)
        end

        def preview_schedule
          result = ScheduledTasks::Schedules::CadencePreview.call(
            input: params[:schedule_input].presence || params[:cron_expression],
            structured_intent: unsafe_hash(params[:structured_intent]),
            timezone: params[:schedule_timezone].presence || ScheduledTasks::Schedules::RecurringSchedule.server_timezone,
            user: Syrus::Host::Current.user
          )

          render json: schedule_preview_json(result)
        end

        def destroy
          template = find_template
          template.destroy!
          head :no_content
        end

        private

        def find_template
          ScheduledTasks::CronTemplate.owned_by(Syrus::Host::Current.user).find(params[:id])
        end

        def template_detail_payload(template)
          {
            template: template_detail_json(template),
            pr_pileup_policies: ScheduledTasks::CronTemplate::PR_PILEUP_POLICIES,
            repositories: template_repositories,
            applied_tasks: template.scheduled_tasks.alive.includes(:repository).order(created_at: :desc).map { |task| task_json(task) }
          }
        end

        def template_index_json(template, applied_tasks_count: nil)
          {
            id: template.id,
            name: template.name,
            description: template.description,
            cron_expression: template.cron_expression,
            schedule_input: template.schedule_input,
            schedule_format: template.schedule_format,
            schedule_expression: template.schedule_expression,
            schedule_explanation: template.schedule_explanation,
            schedule_timezone: template.schedule_timezone,
            next_fire_at: template.next_fire_at&.utc&.iso8601,
            legacy_cron_expression: template.legacy_cron_expression,
            pr_pileup_policy: template.pr_pileup_policy,
            enabled: template.enabled?,
            skill_name: template.skill_name,
            applied_tasks_count: applied_tasks_count || template.scheduled_tasks.alive.count,
            created_at: template.created_at.iso8601,
            updated_at: ScheduledTasks::ScheduleActions.revision(template)
          }
        end

        def template_detail_json(template)
          template_index_json(template).merge(
            prompt: template.prompt,
            skill_args: template.skill_args || {}
          )
        end

        def repository_json(repository)
          {
            id: repository.id,
            slug: repository.slug,
            new_scheduled_task_path: "/repositories/#{repository.id}/scheduled_tasks/new?from_template=#{params[:id]}"
          }
        end

        def template_repositories
          Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user).merge(Syrus::Host::RepositoryRecord.writable_by(Syrus::Host::Current.user)).active
            .order(:owner, :name).map { |repository| repository_json(repository) }
        end

        def task_json(task)
          {
            id: task.id,
            name: task.name,
            state: task.state,
            repository_id: task.repository_id,
            repository_slug: task.repository.slug,
            last_fired_at: task.last_fired_at&.utc&.iso8601,
            scheduled_task_path: ScheduledTasks::SidebarPages.task_path(task.id),
            repository_path: repository_path(task.repository)
          }
        end

        def cron_template_params
          params.expect(cron_template: %i[ name description prompt cron_expression schedule_input schedule_expression schedule_timezone pr_pileup_policy enabled skill_name ])
        end

        def cron_template_skill_args
          plain_json(params.dig(:cron_template, :skill_args).presence || {})
        end

        def assign_skill_validation_context(template)
          repository_id = params.dig(:cron_template, :validation_repository_id).presence
          return if repository_id.nil?

          template.skill_validation_repository = Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user)
            .merge(Syrus::Host::RepositoryRecord.writable_by(Syrus::Host::Current.user)).active.find(repository_id)
        end

        def schedule_preview_json(result)
          {
            valid: result.valid?,
            schedule_input: result.input,
            schedule_format: result.format,
            schedule_expression: result.expression,
            schedule_timezone: result.timezone,
            schedule_explanation: result.explanation,
            next_fire_at: result.next_fire_at,
            cron_expression: result.cron_expression,
            errors: result.errors,
            source: result.source,
            structured_intent: result.structured_intent
          }
        end

        def unsafe_hash(value)
          value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value
        end
      end
    end
  end
end
