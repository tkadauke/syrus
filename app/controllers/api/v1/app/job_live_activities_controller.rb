module Api
  module V1
    module App
      class JobLiveActivitiesController < BaseController
        def create
          job = find_visible_job
          device = Current.user.mobile_devices.active.find_by!(token: params.require(:device_token).to_s.downcase)
          server_identifier = params.require(:server_identifier).to_s
          raise ActiveRecord::RecordNotFound unless device.server_identifier == server_identifier

          expire_stale!
          activity = Current.user.live_activities.find_or_initialize_by(activity_id: params.require(:activity_id))
          activity.assign_attributes(
            job: job,
            mobile_device: device,
            push_token: params.require(:push_token).to_s.downcase,
            server_identifier: server_identifier,
            started_at: Time.current,
            stale_at: LiveActivity::LIFETIME.from_now,
            ended_at: nil,
            last_state: job.state
          )
          LiveActivity.transaction do
            enforce_limit!(except: activity)
            activity.save!
          end
          LiveActivityUpdateJob.perform_later(job.id)
          render json: { live_activity: serialize(activity), state: LiveActivities::State.new(job).as_json }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def destroy
          activity = Current.user.live_activities.find_by!(activity_id: params.require(:activity_id))
          raise ActiveRecord::RecordNotFound unless activity.job_id == find_visible_job.id

          activity.end!
          head :no_content
        end

        private

        def find_visible_job
          policy_scope(Job).find(params[:job_id])
        end

        def expire_stale!
          Current.user.live_activities.where(ended_at: nil).where("stale_at <= ?", Time.current).update_all(ended_at: Time.current, updated_at: Time.current)
        end

        def enforce_limit!(except:)
          active = Current.user.live_activities.active.where.not(id: except.id).order(:started_at, :id)
          active.limit([ active.count - LiveActivity::MAX_ACTIVE_PER_USER + 1, 0 ].max).update_all(ended_at: Time.current, updated_at: Time.current)
        end

        def serialize(activity)
          { activity_id: activity.activity_id, job_id: activity.job_id, stale_at: activity.stale_at.iso8601 }
        end
      end
    end
  end
end
