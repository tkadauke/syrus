module Api
  module V1
    module App
      # Job-less, repository-scoped preview of the current default branch —
      # same PreviewEnvironment/PreviewWorkspace/PreviewProxyMiddleware
      # machinery as JobPreviewController, keyed by repository_id instead of
      # job_id (PreviewEnvironment#job_id is nil for these rows).
      class RepositoryPreviewController < BaseController
        include PreviewLogParams

        PREVIEW_BASE_DOMAIN = ENV.fetch("SYRUS_PREVIEW_BASE_DOMAIN", "lvh.me")

        def show
          repository = find_repository
          return unless repository

          env = repository.preview_environments.order(created_at: :desc).first
          payload = { preview: env ? preview_json(env) : nil }
          render json: payload if preview_stale?(payload)
        end

        def logs
          repository = find_repository
          return unless repository

          env = repository.preview_environments.order(created_at: :desc).first
          unless env
            render_error("not_found", I18n.t("api.repository_preview.not_found"), status: :not_found)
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
          repository = find_repository
          return unless repository

          if repository.archived?
            render_error("validation_failed", I18n.t("api.repository_preview.archived"), status: :unprocessable_content)
            return
          end
          if repository.preview_environments.active.exists?
            render_error("conflict", I18n.t("api.repository_preview.already_active"), status: :conflict)
            return
          end
          begin
            env = repository.preview_environments.create!(state: "starting")
          rescue ActiveRecord::RecordNotUnique
            render_error("conflict", I18n.t("api.repository_preview.already_active"), status: :conflict)
            return
          rescue ActiveRecord::RecordInvalid => e
            raise unless active_preview_conflict?(e)

            render_error("conflict", I18n.t("api.repository_preview.already_active"), status: :conflict)
            return
          end
          render json: { preview: preview_json(env), message: I18n.t("api.preview.starting") }, status: :created
        end

        def destroy
          repository = find_repository
          return unless repository

          env = repository.preview_environments.active.first
          unless env
            render_error("not_found", I18n.t("api.repository_preview.active_not_found"), status: :not_found)
            return
          end
          return head :conflict if params.key?(:action_revision) && params[:action_revision].split("|").last != env.id.to_s

          env.begin_stopping! if env.may_begin_stopping?
          env.save!
          render json: { preview: preview_json(env.reload), message: I18n.t("api.preview.stopping") }
        end

        private

        def find_repository
          repository = find_readable_repository
          return repository if %w[show logs].include?(action_name)

          if params.key?(:action_revision) && (params[:account].to_s != Current.user.id.to_s ||
              params[:action_revision] != ::Actions::Providers::Repositories.revision(repository))
            head :conflict
            return
          end
          find_writable_repository(repository.id)
        end

        def preview_json(env)
          {
            id: env.id,
            state: env.state,
            url: env.running? ? env.preview_url(PREVIEW_BASE_DOMAIN) : nil,
            expires_at: env.expires_at&.iso8601,
            error_message: env.error_message
          }
        end

        def active_preview_conflict?(error)
          error.record.is_a?(PreviewEnvironment) &&
            error.record.errors.added?(:base, :active_owner_conflict)
        end
      end
    end
  end
end
