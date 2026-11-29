module Api
  module V1
    module App
      class LiveActivitiesController < BaseController
        def create
          job = policy_scope(Job).find(params.require(:job_id))
          authorize job, :show?
          device = Current.user.mobile_devices.active.find_by!(server_identifier: params.require(:server_identifier))

          LiveActivity.transaction do
            activity = Current.user.live_activities.find_or_initialize_by(activity_id: params.require(:activity_id))
            if activity.new_record?
              excess = Current.user.live_activities.active.count - LiveActivity::MAX_PER_USER + 1
              Current.user.live_activities.active.order(:started_at).limit([excess, 0].max).each(&:end!)
            end
            activity.assign_attributes(job: job, mobile_device: device, push_token: params.require(:push_token).downcase,
              started_at: activity.started_at || Time.current, expires_at: LiveActivity::LIFETIME.from_now,
              ended_at: nil, last_state: job.state)
            created = activity.new_record?
            activity.save!
            LiveActivityUpdateJob.perform_later(job.id)
            render json: { activity_id: activity.activity_id, expires_at: activity.expires_at }, status: (created ? :created : :ok)
          end
        end

        def destroy
          activity = Current.user.live_activities.find_by!(activity_id: params[:id])
          activity.end!
          head :no_content
        end
      end
    end
  end
end
