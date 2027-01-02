module Api
  module V1
    module App
      module Admin
        class RecoveryController < BaseController
          rescue_from ::Actions::RecoveryRequest::Stale, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound,
            RepositoryContent::Error, GithubCredentialsUnavailable, Octokit::Error, Faraday::Error, ArgumentError, with: :stale

          def preview
            render json: recovery.preview
          end

          def submit
            render json: { chat_id: recovery.submit!(params.expect(:token)) }
          end

          private

          def recovery
            raise ::Actions::RecoveryRequest::Stale unless Current.user.reload.id == params[:account]

            target = ::Actions::Catalog.identity(params.expect(target: %i[type id revision]).to_h) if params[:target]
            raise ::Actions::RecoveryRequest::Stale if params[:target] && !target

            fields = params.expect(fields: %i[reason mode train_id provider positive_evidence workflow_id chat_id run_id event
              repair_status head_sha confirmation]).to_h
            ::Actions::RecoveryRequest.new(Current.user, params.expect(:command), target, fields)
          end

          def stale
            render_error("recovery_target_changed", I18n.t("recovery_actions.stale"), status: :conflict)
          end
        end
      end
    end
  end
end
