module Api
  module V1
    module App
      class JobPreviewController < BaseController
        include PreviewLogParams

        PREVIEW_BASE_DOMAIN = ENV.fetch("SYRUS_PREVIEW_BASE_DOMAIN", "lvh.me")

        def show
          job = find_readable_job
          env = job.preview_environments.order(created_at: :desc).first
          payload = { preview: env ? preview_json(env) : nil }
          # The project list is static while the panel polls; the poll sets projects=0
          # after the first load. Omitted/any other value keeps the full payload.
          unless params[:projects].to_s == "0"
            payload[:preview_projects] = preview_projects(job).to_a
            payload[:unavailable_reason] = preview_projects(job).unavailable_reason
          end
          render json: payload if preview_stale?(payload)
        end

        def logs
          job = find_readable_job
          env = job.preview_environments.order(created_at: :desc).first
          unless env && (!params.key?(:preview_id) || env.id.to_s == params[:preview_id])
            render_error("not_found", I18n.t("api.job_preview.not_found"), status: :not_found)
            return
          end

          begin
            logs = PreviewLogClient.call(env, lines: preview_log_lines, since: preview_log_since)
          rescue PreviewLogClient::Unavailable
            render_error("preview_logs_unavailable", I18n.t("api.preview.logs_unavailable"), status: :service_unavailable)
            return
          end

          payload = { preview: preview_json(env), logs: logs.map { |log| preview_log_json(log) } }
          render json: payload if preview_stale?(payload)
        end

        def create
          return unless job = find_mutable_job
          return if reject_stale_job_revision?(job)

          unless job.previewable?
            render_error("validation_failed", I18n.t("api.job_preview.not_previewable"), status: :unprocessable_content)
            return
          end
          if job.preview_environments.active.exists?
            render_error("conflict", I18n.t("api.job_preview.already_active"), status: :conflict)
            return
          end
          selection = preview_projects(job)
          unless selection.available?
            render_error("preview_unavailable", preview_unavailable_message(selection), status: :unprocessable_content)
            return
          end
          project = selected_preview_project(selection)
          unless project
            render_error("preview_project_required", I18n.t("api.job_preview.project_required"), status: :unprocessable_content)
            return
          end

          begin
            env = job.preview_environments.create!(state: "starting", project_id: project.id)
          rescue ActiveRecord::RecordNotUnique
            render_error("conflict", I18n.t("api.job_preview.already_active"), status: :conflict)
            return
          rescue ActiveRecord::RecordInvalid => e
            raise unless active_preview_conflict?(e)

            render_error("conflict", I18n.t("api.job_preview.already_active"), status: :conflict)
            return
          end
          render json: { preview: preview_json(env, project: project), preview_projects: selection.to_a, message: I18n.t("api.preview.starting") }, status: :created
        end

        def destroy
          return unless job = find_mutable_job
          return if reject_stale_job_revision?(job)

          env = job.preview_environments.active.first
          unless env && (!params.key?(:preview_id) || env.id.to_s == params[:preview_id])
            render_error("not_found", I18n.t("api.job_preview.active_not_found"), status: :not_found)
            return
          end
          env.begin_stopping! if env.may_begin_stopping?
          env.save!
          render json: { preview: preview_json(env.reload), message: I18n.t("api.preview.stopping") }
        end

        private

        def find_readable_job
          find_readable_job_by_ref(includes: [ :repository, :preview_environments ])
        end

        def find_mutable_job
          find_mutable_job_by_ref(includes: [ :repository, :preview_environments ])
        end

        def preview_json(env, project: nil)
          project ||= preview_project_for(env)
          {
            id: env.id,
            state: env.state,
            url: env.running? ? env.preview_url(PREVIEW_BASE_DOMAIN) : nil,
            expires_at: env.expires_at&.iso8601,
            error_message: env.error_message,
            error_reason: env.error_reason,
            project_id: env.project_id,
            project_label: project&.label
          }
        end

        def preview_projects(job)
          @preview_projects ||= ::App::PreviewProjects.for_job(job)
        end

        def selected_preview_project(selection)
          return selection.choices.first if selection.single? && !params.key?(:project_id)

          selection.choice(params[:project_id])
        end

        def preview_project_for(env)
          return nil if env.project_id.blank?

          ::App::PreviewProjects.for_job(env.job).choice(env.project_id)
        end

        def preview_unavailable_message(selection)
          if selection.unavailable_reason == "no_affected_preview_project"
            I18n.t("api.job_preview.no_affected_preview_project")
          else
            I18n.t("api.job_preview.no_preview_configured")
          end
        end

        def active_preview_conflict?(error)
          error.record.is_a?(PreviewEnvironment) &&
            error.record.errors.added?(:base, :active_owner_conflict)
        end
      end
    end
  end
end
