module Api
  module V1
    module App
      module Admin
        # Admin surface for the shared sccache compiler-cache bucket
        # : footprint stats, plus a confirm-before-destructive-
        # action flow for clearing it (full or scoped by age). Clearing
        # never fires directly off `create` — it creates a `pending`
        # BuildCache::ClearRequest with a required audit reason, and a
        # separate `confirm` call actually mutates the bucket. See
        # BuildCache::ClearRequest.
        class BuildCacheController < Syrus::Host::AppAdminController
          before_action :check_action_account

          def show
            render json: payload.show(include_stats: include_stats?)
          end

          def stats
            render json: payload.stats
          end

          def create_clear_request
            request = BuildCache::ClearRequest.new(clear_request_params.merge(user: Syrus::Host::Current.user))
            if request.save
              render json: payload.request(request), status: :created
            else
              render_error("validation_failed", request.errors.full_messages.to_sentence, status: :unprocessable_content)
            end
          rescue ActiveRecord::RecordNotUnique
            render_error("validation_failed", "Another clear request is already pending.", status: :unprocessable_content)
          end

          def confirm_clear_request
            request = BuildCache::ClearRequest.find(params[:id])
            if request.confirm!(user: Syrus::Host::Current.user, expected_revision: params[:revision])
              render json: payload.request(request.reload)
            else
              render_error("cannot_confirm", "Request is no longer pending, or the build cache bucket is not configured.",
                           status: :unprocessable_content)
            end
          end

          def cancel_clear_request
            request = BuildCache::ClearRequest.find(params[:id])
            if request.cancel!(expected_revision: params[:revision])
              render json: payload.request(request.reload)
            else
              render_error("cannot_cancel", "Request is no longer pending.", status: :unprocessable_content)
            end
          end

          private

          def check_action_account
            return unless params[:account] || params[:revision]

            head :conflict unless BuildCache.enabled? && current_user.id.to_s == params[:account].to_s &&
              !Syrus::Host::Current.delegated_repository_ids
          end

          def payload
            ::BuildCache::Payload.new(params: params)
          end

          def include_stats?
            ActiveModel::Type::Boolean.new.cast(params[:include_stats])
          end

          def clear_request_params
            params.expect(admin_build_cache_clear_request: %i[ scope older_than_days reason ])
          end
        end
      end
    end
  end
end
