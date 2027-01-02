module Api
  module V1
    module App
      class InsightScheduleConfigsController < Syrus::Host::AppController
        before_action :require_agent_insights_feature

        def show
          repository = find_repository
          return unless repository

          config = AgentInsights::ScheduleConfig.for_repository(repository)
          render json: config_json(config).merge(schedule_revision: schedule_revision(config))
        end

        def update
          repository = find_repository
          return unless repository
          return unless authorize_repository_admin!(repository)

          repository.with_lock do
            config = AgentInsights::ScheduleConfig.for_repository(repository)
            if stale_action?(repository, config)
              head :conflict
              next
            end

            config ||= AgentInsights::ScheduleConfig.new(repository: repository)
            if config.update(config_params)
              render json: { message: "Insight scheduling settings saved.", config: config_json(config) }
            else
              render_error("validation_failed", config.errors.full_messages.join("; "), status: :unprocessable_content)
            end
          end
        end

        private

        def schedule_revision(config)
          config&.updated_at&.iso8601(6) || "default"
        end

        def stale_action?(repository, config)
          return false unless params.key?(:action_account) || params.key?(:action_revision) || params.key?(:schedule_revision)

          repository.archived? || params[:action_account] != Syrus::Host::Current.user.id ||
            params[:action_revision] != repository.slug || params[:schedule_revision] != schedule_revision(config)
        end

        def require_agent_insights_feature
          render_error("agent_insights_disabled", "Agent Insights is not enabled.", status: :forbidden) unless AgentInsights.enabled?
        end

        def find_repository
          repo = Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user).find_by(id: params[:id])
          render_error("not_found", "Repository not found.", status: :not_found) unless repo
          repo
        end

        def config_params
          params.permit(:enabled, :min_jobs_since_last_run, :max_jobs_since_last_run)
        end

        def config_json(config)
          if config
            {
              enabled: config.enabled,
              min_jobs_since_last_run: config.min_jobs_since_last_run,
              max_jobs_since_last_run: config.max_jobs_since_last_run
            }
          else
            {
              enabled: false,
              min_jobs_since_last_run: AgentInsights::ScheduleConfig.column_defaults["min_jobs_since_last_run"] || 5,
              max_jobs_since_last_run: AgentInsights::ScheduleConfig.column_defaults["max_jobs_since_last_run"] || 10
            }
          end
        end
      end
    end
  end
end
