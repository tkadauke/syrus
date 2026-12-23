module Api
  module V1
    module App
      # The signed-in user's own default for previewing a repository's HTML
      # files. There is deliberately no way to read or write another user's
      # preference, and nothing in the repository (`.syrus.yml`, file content)
      # feeds into it.
      class RepositoryPreviewPreferencesController < BaseController
        def show
          repository = find_readable_repository
          render json: payload(repository)
        end

        def update
          repository = find_readable_repository
          mode = params[:mode].to_s
          unless RepositoryPreviewPreference::MODES.include?(mode)
            return render_error("validation_failed", "Mode must be one of: #{RepositoryPreviewPreference::MODES.join(", ")}.", status: :unprocessable_content)
          end

          preference = RepositoryPreviewPreference.find_or_initialize_by(user_id: Current.user.id, repository_id: repository.id)
          preference.update!(mode: mode)
          render json: payload(repository)
        end

        private

        def payload(repository)
          { repository_id: repository.id, mode: RepositoryPreviewPreference.mode_for(Current.user, repository), modes: RepositoryPreviewPreference::MODES }
        end
      end
    end
  end
end
