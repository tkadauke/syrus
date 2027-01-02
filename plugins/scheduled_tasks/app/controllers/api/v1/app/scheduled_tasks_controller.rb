module Api
  module V1
    module App
      class ScheduledTasksController < Syrus::Host::AppController
        def index
          render json: scheduled_tasks_index_payload
        end

        def show
          task = find_task
          render json: scheduled_task_detail_payload(task)
        end

        def new
          repository = find_repository
          task = ScheduledTasks::Task.new(
            repository: repository,
            user: Syrus::Host::Current.user,
            kind: "cron",
            pr_pileup_policy: "skip"
          )
          from_template = nil

          if params[:duplicate].present?
            source = ScheduledTasks::ScheduleActions.scope(Syrus::Host::Current.user, "duplicate", repository_id: repository.id)
              .find(params[:duplicate])
            unless ScheduledTasks::ScheduleActions.revision(source) == params[:revision]
              return render_error("stale_action", I18n.t("scheduled_tasks.actions.stale"), status: :conflict)
            end
            task.assign_attributes(source.attributes.slice("name", "prompt", "skill_name", "skill_args", "kind",
              "cron_expression", "schedule_input", "schedule_expression", "schedule_timezone", "fire_at",
              "pr_pileup_policy", "auto_approve_mode"))
          elsif params[:from_template].present?
            from_template = ScheduledTasks::CronTemplate.where(user_id: Syrus::Host::Current.user.id).find_by(id: params[:from_template])
            assign_from_template(task, from_template) if from_template
          elsif params[:preset].present?
            ScheduledTasks::RecommendationPresets.apply(task, params[:preset])
          end

          render json: scheduled_task_form_payload(task, repository: repository, from_template: from_template)
        end

        def new_repository_options
          render json: { repositories: available_repositories.map { |repository| repository_json(repository) } }
        end

        def repository_index
          repository = find_repository
          render json: repository_scheduled_tasks_payload(repository)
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

        def create
          repository = find_writable_repository
          return unless repository

          task = ScheduledTasks::Task.new(scheduled_task_params.merge(repository: repository))
          task.skill_args = scheduled_task_skill_args
          task.user = Syrus::Host::Current.user
          task.structured_intent = unsafe_hash(params.dig(:scheduled_task, :structured_intent))
          if params[:from_template].present?
            template = ScheduledTasks::CronTemplate.where(user_id: Syrus::Host::Current.user.id).find_by(id: params[:from_template])
            assign_from_template(task, template) if template
          end

          binding = params.dig(:scheduled_task, :action_source)
          ScheduledTasks::ScheduleActions.with_draft(binding, "duplicate", repository_id: repository.id) do |source|
            task.duplicate_source = source
            if task.save
              render json: task_mutation_payload(task, "Scheduled task created."), status: :created
            else
              render_error("validation_failed", task.errors.full_messages.to_sentence,
                           status: :unprocessable_content)
            end
          end
        rescue Syrus::Host::Actions::Stale
          render_error("stale_action", I18n.t("scheduled_tasks.actions.stale"), status: :conflict)
        end

        def repository_update
          repository = find_repository
          task = find_repository_task(repository)
          return unless authorize_repository_write!(repository)

          enabled = ActiveModel::Type::Boolean.new.cast(params[:enabled])
          if enabled
            return render_fired_one_shot_resume_error if task.one_shot? && task.fired?

            task.resume!
            message = "Scheduled task enabled."
          else
            task.pause!(reason: "operator")
            message = "Scheduled task disabled."
          end

          render json: repository_task_mutation_payload(task.reload, message)
        end

        def repository_destroy
          repository = find_repository
          task = find_repository_task(repository)
          return unless authorize_repository_write!(repository)

          task.soft_delete!

          render json: repository_task_mutation_payload(task.reload, "Scheduled task deleted.")
        rescue ActiveRecord::RecordInvalid => error
          render_error("validation_failed", error.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def update
          task = find_mutable_task
          return unless task

          binding = params.dig(:scheduled_task, :action_source)
          ScheduledTasks::ScheduleActions.with_draft(binding, "edit", id: params[:id]) do |locked|
            task = locked if locked
            task.structured_intent = unsafe_hash(params.dig(:scheduled_task, :structured_intent))
            task.skill_args = scheduled_task_skill_args

            if task.update(scheduled_task_params)
              render json: task_mutation_payload(task, "Scheduled task updated.")
            else
              render_error("validation_failed", task.errors.full_messages.to_sentence,
                           status: :unprocessable_content)
            end
          end
        rescue Syrus::Host::Actions::Stale
          render_error("stale_action", I18n.t("scheduled_tasks.actions.stale"), status: :conflict)
        end

        def destroy
          task = find_mutable_task
          return unless task

          task.soft_delete!

          render json: task_mutation_payload(task.reload, "Scheduled task archived.")
        rescue ActiveRecord::RecordInvalid => error
          render_error("validation_failed", error.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def pause
          task = find_mutable_task
          return unless task

          task.pause!(reason: "operator")

          render json: task_mutation_payload(task.reload, "Paused.")
        end

        def resume
          task = find_mutable_task
          return unless task
          return render_fired_one_shot_resume_error if task.one_shot? && task.fired?

          task.resume!

          render json: task_mutation_payload(task.reload, "Resumed.")
        end

        def fire_now
          task = find_mutable_task
          return unless task

          if task.archived? || task.fired?
            render_error("not_fireable", "Task isn't fireable in its current state.", status: :unprocessable_content)
            return
          end

          result = ScheduledTasks::Fire.new(task).call
          message = result.fired? ? "Fired (#{result.job.slug})." : "Fire skipped: #{result.reason}."
          render json: task_mutation_payload(task.reload, message)
        rescue StandardError => e
          Rails.logger.warn("[API ScheduledTasks#fire_now] task ##{task&.id}: #{e.class}: #{e.message}")
          render_error("fire_failed", "Fire failed: #{e.message}", status: :unprocessable_content)
        end

        private

        def render_fired_one_shot_resume_error
          render_error(
            "not_resumable",
            "A fired one-shot task cannot be resumed.",
            status: :unprocessable_content
          )
        end

        def scheduled_tasks_index_payload
          tasks = ScheduledTasks::Task.alive.where(user: Syrus::Host::Current.user).includes(:repository)
          {
            active_tasks: tasks.where(state: %w[ scheduled paused auto_paused ]).order(:created_at).map { |task| task_row_json(task) },
            fired_one_shots: tasks.where(state: "fired").order(updated_at: :desc).limit(20).map { |task| task_row_json(task) },
            archived_tasks: ScheduledTasks::Task.archived.where(user: Syrus::Host::Current.user).includes(:repository).order(archived_at: :desc).limit(20).map { |task| task_row_json(task) },
            options: scheduled_task_options
          }
        end

        def scheduled_task_detail_payload(task)
          {
            task: task_detail_json(task),
            recent_jobs: Syrus::Host::JobRecord.visible_to(Syrus::Host::Current.user, scope: task.jobs).order(created_at: :desc).limit(20).map { |job| recent_job_json(job) },
            options: scheduled_task_options
          }
        end

        def task_mutation_payload(task, message)
          { task: task_detail_json(task), message: message }
        end

        def repository_task_mutation_payload(task, message)
          { task: repository_task_json(task), message: message }
        end

        def scheduled_task_form_payload(task, repository:, from_template:)
          {
            task: task_form_json(task),
            repository: repository_json(repository),
            from_template: from_template ? cron_template_json(from_template) : nil,
            options: scheduled_task_options
          }
        end

        def repository_scheduled_tasks_payload(repository)
          tasks = ScheduledTasks::Task
            .where(repository_id: repository.id, user: Syrus::Host::Current.user)
            .alive
            .includes(:repository)
            .order(Arel.sql("CASE state WHEN 'scheduled' THEN 0 ELSE 1 END"), created_at: :desc)

          {
            repository: repository_json(repository),
            tasks: tasks.map { |task| repository_task_json(task) },
            new_scheduled_task_path: "/repositories/#{repository.id}/scheduled_tasks/new",
            options: scheduled_task_options
          }
        end

        def task_summary_json(task)
          {
            revision: ScheduledTasks::ScheduleActions.revision(task),
            id: task.id,
            name: task.name,
            kind: task.kind,
            state: task.state,
            repository: repository_json(task.repository),
            schedule_label: schedule_label(task),
            schedule_explanation: task.schedule_explanation,
            schedule_timezone: task.schedule_timezone,
            schedule_expression: task.schedule_expression,
            next_fire_at: task.next_fire_at&.utc&.iso8601,
            last_fired_at: task.last_fired_at&.utc&.iso8601,
            archived_at: task.archived_at&.iso8601,
            consecutive_failure_count: task.consecutive_failure_count,
            coworker_id: task.attributes["coworker_id"],
            system_key: task.system_key,
            scheduled_task_path: ScheduledTasks::SidebarPages.task_path(task.id)
          }
        end

        def task_row_json(task)
          {
            id: task.id,
            name: task.name,
            state: task.state,
            repository_id: task.repository_id,
            repository_slug: task.repository.slug,
            repository_path: repository_path(task.repository),
            schedule_label: schedule_label(task),
            next_fire_at: task.next_fire_at&.utc&.iso8601,
            last_fired_at: task.last_fired_at&.utc&.iso8601,
            system_key: task.system_key,
            scheduled_task_path: ScheduledTasks::SidebarPages.task_path(task.id)
          }
        end

        def task_detail_json(task)
          task_summary_json(task).merge(
            prompt: task.prompt,
            skill_name: task.skill_name,
            skill_args: task.skill_args || {},
            cron_expression: task.cron_expression,
            hourly_cron_expression: task.hourly_cron_expression,
            schedule_input: task.schedule_input,
            schedule_format: task.schedule_format,
            schedule_expression: task.schedule_expression,
            schedule_explanation: task.schedule_explanation,
            schedule_timezone: task.schedule_timezone,
            legacy_cron_expression: task.legacy_cron_expression,
            fire_at: task.fire_at&.utc&.iso8601,
            next_fire_at: task.next_fire_at&.utc&.iso8601,
            pr_pileup_policy: task.pr_pileup_policy,
            auto_approve_mode: task.auto_approve_mode,
            auto_approve_preview: auto_approve_preview(task),
            last_successful_fire_at: task.last_successful_fire_at&.utc&.iso8601,
            archived: task.archived?,
            fireable: !task.archived? && !task.fired?,
            pausable: task.state == "scheduled",
            resumable: task.paused? || task.auto_paused?,
            editable: !task.archived? && !task.system_schedule?
          )
        end

        def repository_task_json(task)
          task_detail_json(task).merge(active: task.active?)
        end

        def task_form_json(task)
          {
            id: task.id,
            name: task.name,
            kind: task.kind,
            cron_expression: task.cron_expression,
            schedule_input: task.schedule_input || task.cron_expression,
            schedule_format: task.schedule_format || "rrule",
            schedule_expression: task.schedule_expression,
            schedule_explanation: task.schedule_explanation,
            schedule_timezone: task.schedule_timezone || ScheduledTasks::Schedules::RecurringSchedule.server_timezone,
            fire_at: task.fire_at&.utc&.iso8601,
            pr_pileup_policy: task.pr_pileup_policy,
            auto_approve_mode: task.auto_approve_mode,
            prompt: task.prompt,
            skill_name: task.skill_name,
            skill_args: task.skill_args || {},
            cron_template_id: task.cron_template_id
          }
        end

        def repository_json(repository)
          {
            id: repository.id,
            slug: repository.slug,
            repository_path: repository_path(repository)
          }
        end

        def cron_template_json(template)
          {
            id: template.id,
            name: template.name,
            schedule_input: template.schedule_input,
            schedule_expression: template.schedule_expression,
            schedule_explanation: template.schedule_explanation,
            schedule_timezone: template.schedule_timezone,
            cron_template_path: ScheduledTasks::SidebarPages.template_path(template.id)
          }
        end

        def recent_job_json(job)
          {
            id: job.id,
            state: job.state,
            closure_reason: job.closure_reason,
            pr_number: job.pr_number,
            external_pr_number: job.external_pr_number,
            created_at: job.created_at.iso8601,
            job_path: job_path(job)
          }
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

        def scheduled_task_options
          {
            kinds: ScheduledTasks::Task::KINDS,
            pr_pileup_policies: ScheduledTasks::Task::PR_PILEUP_POLICIES,
            auto_approve_modes: Syrus::Host::AutoApproveModes.options
          }
        end

        def schedule_label(task)
          if task.cron?
            task.schedule_explanation || task.display_cron_expression
          else
            task.fire_at&.utc&.strftime("%Y-%m-%d %H:%M UTC")
          end
        end

        def auto_approve_preview(task)
          Syrus::Host::AutoApproveModes.option_for(task.auto_approve_mode)&.fetch(:preview)
        end

        def assign_from_template(task, template)
          task.assign_attributes(
            name: template.name,
            prompt: template.prompt,
            skill_name: template.skill_name,
            skill_args: template.skill_args || {},
            cron_expression: template.cron_expression,
            schedule_input: template.schedule_input || template.cron_expression,
            schedule_expression: template.schedule_expression,
            schedule_timezone: template.schedule_timezone,
            pr_pileup_policy: template.pr_pileup_policy,
            cron_template: template
          )
        end

        def find_repository
          Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user).find(params[:repository_id])
        end

        def available_repositories
          Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user).merge(Syrus::Host::RepositoryRecord.writable_by(Syrus::Host::Current.user)).active.order(:owner, :name)
        end

        def find_task
          ScheduledTasks::Task.owned_by(Syrus::Host::Current.user).find(params[:id])
        end

        def find_mutable_task
          task = find_task
          return task if authorize_repository_write!(task.repository)

          nil
        end

        def find_repository_task(repository)
          ScheduledTasks::Task.where(repository_id: repository.id, user: Syrus::Host::Current.user).find(params[:id])
        end

        def scheduled_task_params
          params.expect(scheduled_task: %i[ name prompt kind cron_expression schedule_input schedule_expression schedule_timezone fire_at pr_pileup_policy auto_approve_mode skill_name ])
        end

        def scheduled_task_skill_args
          plain_json(params.dig(:scheduled_task, :skill_args).presence || {})
        end
      end
    end
  end
end
