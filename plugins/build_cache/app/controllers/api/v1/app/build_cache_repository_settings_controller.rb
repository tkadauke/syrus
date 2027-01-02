module Api
  module V1
    module App
      # Per-repository opt-in for sccache SCCACHE_BASEDIRS path normalization
      # (see BuildCache::RepositorySettings, config/syrus_docs/sccache_build_cache.md's
      # "Cache-safe coverage recipe"). Deliberately narrow: the only setting
      # here is `basedirs_safe`, gated behind a repository the current user
      # can actually see. Repository-wide mutations require repository admin
      # access.
      class BuildCacheRepositorySettingsController < Syrus::Host::AppController
        def show
          repository = find_repository
          return unless repository

          data = settings_json(BuildCache::RepositorySettings.for_repository(repository))
          if params[:revision]
            return unless authorize_repository_admin!(repository)
            return head :conflict unless current_target?(repository)

            data[:repository] = "#{repository.owner}/#{repository.name}"
          end
          render json: data
        end

        def update
          repository = find_repository
          return unless repository
          return unless authorize_repository_admin!(repository)

          repository.with_lock do
            return head :conflict if params[:revision] && !current_target?(repository)

            save_settings(repository)
          end
        end

        private

        def current_target?(repository)
          BuildCache.enabled? && current_user.admin? && !Syrus::Host::Current.delegated_repository_ids &&
            current_user.id.to_s == params[:account].to_s && BuildCache::Actions.revision(repository) == params[:revision]
        end

        def save_settings(repository)
          settings = BuildCache::RepositorySettings.for_repository(repository) ||
            BuildCache::RepositorySettings.new(repository: repository)
          settings.assign_attributes(settings_params)

          if settings.save
            render json: settings_json(settings)
          else
            render_error("validation_failed", settings.errors.full_messages.to_sentence, status: :unprocessable_content)
          end
        end

        def find_repository
          repo = Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user).active.find_by(id: params[:id])
          render_error("not_found", "Repository not found.", status: :not_found) unless repo
          repo
        end

        def settings_params
          params.permit(:basedirs_safe)
        end

        def settings_json(settings)
          { basedirs_safe: settings&.basedirs_safe? || false }
        end
      end
    end
  end
end
