module Api
  module V1
    module App
      # Repository-level deploy request for repositories whose changes don't
      # land through a Syrus Job (for example a land script that pushes to the
      # default branch). Needs no Job: it enqueues the same admission job a
      # continuous deploy uses, so the concurrency guard, the
      # `min_interval_minutes` throttle and the synthetic anchor Job all apply.
      class RepositoryDeploysController < BaseController
        SHA_PATTERN = /\A\h{7,64}\z/

        def create
          repository = find_writable_repository(params[:id])
          return unless repository

          sha = params[:sha].to_s.strip.presence
          if sha && !SHA_PATTERN.match?(sha)
            render_error("validation_failed", "sha must be a hexadecimal commit id.", status: :unprocessable_content)
            return
          end
          unless ::App::DeployAvailability.configured?(repository, user: Current.user)
            render_error("validation_failed", "No deploy: block is configured in #{repository.slug}'s .syrus.yml on its default branch.", status: :unprocessable_content)
            return
          end

          MaybeDeployJob.perform_later(repository.id, sha: sha, explicit: true)
          render json: {
            message: "Deploy requested; it launches once the concurrency and throttle checks pass.",
            repository_id: repository.id,
            sha: sha
          }, status: :accepted
        end
      end
    end
  end
end
