module Api
  module V1
    module App
      class JobClaimsController < BaseController
        include JobActionTarget
        guard_job_actions create: "claim", destroy: "release", update_owner: "owner"

        def create
          job = find_job
          return unless authorize_claim!(job)
          if job.claimed_by_user_id.present? && job.claimed_by_user_id != Current.user.id
            render_error("validation_failed", claims_t("already_claimed"), status: :unprocessable_content)
            return
          end

          result = JobExecutionOwnership.claim!(job: job, user: Current.user)
          render_claim(result.job, message: claim_message(result), ownership_result: result)
        end

        def destroy
          job = find_job
          return unless authorize_unclaim!(job)
          unless job.claimed_by_user_id == Current.user.id
            render_error("forbidden", claims_t("release_forbidden"), status: :forbidden)
            return
          end

          result = JobExecutionOwnership.release_claim!(job: job)
          render_claim(result.job.reload, message: claims_t("released"), ownership_result: result)
        end

        def update_owner
          job = find_job
          return unless authorize_administer!(job)

          owner = find_owner_user
          return unless owner

          unless job.repository.member_at_least?(owner, "read")
            render_error("validation_failed", claims_t("owner_requires_repository_access"), status: :unprocessable_content)
            return
          end

          result = JobExecutionOwnership.assign_owner!(job: job, user: owner)
          render_claim(result.job, message: owner_message(result), ownership_result: result)
        end

        private

        def authorize_claim!(job)
          return true if JobPolicy.new(Current.user, job).claim?

          render_error("forbidden", claims_t("release_forbidden"), status: :forbidden)
          false
        end

        def authorize_unclaim!(job)
          return true if JobPolicy.new(Current.user, job).unclaim?

          render_error("forbidden", claims_t("release_forbidden"), status: :forbidden)
          false
        end

        def authorize_administer!(job)
          return true if JobPolicy.new(Current.user, job).administer?

          render_error("forbidden", I18n.t("api.base.admin_forbidden"), status: :forbidden)
          false
        end

        def find_job
          find_job_by_ref(policy_scope(Job).includes(:repository, :owner_user, :claimed_by_user), params[:job_id])
        end

        def find_owner_user
          owner_user_id = params[:owner_user_id].presence || params.dig(:job, :owner_user_id).presence
          unless owner_user_id
            render_error("validation_failed", claims_t("choose_owner"), status: :unprocessable_content)
            return nil
          end

          User.find_by(id: owner_user_id).tap do |owner|
            render_error("not_found", claims_t("owner_not_found"), status: :not_found) unless owner
          end
        end

        def render_claim(job, message:, ownership_result: nil)
          AppEvents.broadcast(
            user: Current.user,
            type: "updated",
            resource: "job",
            id: job.id,
            changed: [ "claim" ]
          )

          render json: {
            message: message,
            job: {
              id: job.id,
              owner_user_id: job.owner_user_id,
              owner_user: owner_user_json(job.owner_user),
              claimed_at: job.claimed_at&.iso8601,
              claimed_by_user: owner_json(job.claimed_by_user),
              claimed_by_current_user: job.claimed_by_user_id == Current.user.id,
              execution_takeover: execution_takeover_json(ownership_result)
            }
          }
        end

        def claim_message(result)
          return claims_t("claimed_execution_unchanged") if result.execution_unchanged?

          claims_t("claimed")
        end

        def owner_message(result)
          return claims_t("owner_assigned_execution_unchanged") if result.execution_unchanged?

          claims_t("owner_assigned")
        end

        def execution_takeover_json(result)
          return unless result

          {
            rebound: result.execution_rebound?,
            unchanged_reason: result.execution_unchanged_reason,
            workflow_id: result.workflow&.id
          }.compact
        end

        def claims_t(key)
          t("api.job_claims.#{key}")
        end

        def owner_json(user)
          return unless user

          {
            id: user.id,
            display_name: user.display_name,
            profile_path: profile_path(user)
          }
        end

        def owner_user_json(user)
          return unless user

          {
            id: user.id,
            email_address: user.email_address,
            display_name: user.display_name,
            profile_path: profile_path(user)
          }
        end
      end
    end
  end
end
